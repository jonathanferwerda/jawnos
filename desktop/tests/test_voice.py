"""Unit tests for the desktop wake-word listener's pure pieces.

The audio and the gate want a real microphone and the native helper; these
cover the parts that can be wrong without either:
`python3 -m unittest discover -s desktop/tests -p 'test_voice.py'`.
"""

import json
import math
import os
import socket
import struct
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import usage, voice  # noqa: E402


class PhraseTests(unittest.TestCase):
    def test_wake_phrase_is_dropped(self):
        self.assertEqual(voice.strip_wake_phrase("hey jawn, what time is it"),
                         "what time is it")
        self.assertEqual(voice.strip_wake_phrase("Hey Jawn: play music"),
                         "play music")
        self.assertEqual(voice.strip_wake_phrase("okay jawn what is this"),
                         "what is this")
        self.assertEqual(voice.strip_wake_phrase("jawn do, turn it off"),
                         "turn it off")
        self.assertEqual(voice.strip_wake_phrase("hey, jawn, play music"),
                         "play music")
        self.assertEqual(voice.strip_wake_phrase("Hey John, play music"),
                         "play music")
        self.assertEqual(voice.strip_wake_phrase("Hey, Jon. Stop the wake word."),
                         "Stop the wake word.")

    def test_the_phrase_alone_is_empty(self):
        self.assertEqual(voice.strip_wake_phrase("Hey Jawn."), "")
        self.assertEqual(voice.strip_wake_phrase("jawn do!"), "")

    def test_a_sentence_that_starts_with_jawn_is_kept(self):
        self.assertEqual(voice.strip_wake_phrase("Jawn's birthday is in May"),
                         "Jawn's birthday is in May")
        # A bare name is the door only when punctuation follows it; without the
        # separator it is a person (or a film title), not the wake phrase.
        self.assertEqual(voice.strip_wake_phrase("John Paul is playing"),
                         "John Paul is playing")

    def test_a_bare_name_the_gate_left_behind_is_dropped(self):
        # Whisper drops "Hey" often: the command then arrives as "John, ...".
        self.assertEqual(voice.strip_wake_phrase("John, leave full screen."),
                         "leave full screen.")
        self.assertEqual(voice.strip_wake_phrase("John. Play music."),
                         "Play music.")
        self.assertEqual(voice.strip_wake_phrase("jawn: pause the music"),
                         "pause the music")
        # Whisper can hear the phrase as a sentence about John; the punctuation
        # marks it as the door, so the command after it still takes the fast path.
        self.assertEqual(voice.strip_wake_phrase("You're John. Pause the music."),
                         "Pause the music.")
        self.assertEqual(voice.strip_wake_phrase("You are Jawn, play music"),
                         "play music")
        self.assertEqual(voice.strip_wake_phrase("You're John's friend"),
                         "You're John's friend")

    def test_bye_and_new_topic(self):
        self.assertTrue(voice.is_bye("bye jawn"))
        self.assertTrue(voice.is_bye("That's all, jawn."))
        self.assertFalse(voice.is_bye("goodbye"))
        self.assertTrue(voice.is_new_topic("new topic"))
        self.assertTrue(voice.is_new_topic("hey jawn, start over"))
        self.assertFalse(voice.is_new_topic("forget that rule"))


class TranscriptTests(unittest.TestCase):
    def test_a_lone_letter_is_a_fragment(self):
        for said in ("Q", "q.", "Q!", "", "Thank you.", "Thanks for watching",
                     "cue", "uh"):
            self.assertTrue(voice.transcript_fragment(said), said)
        for said in ("Pause.", "Play music.", "Stop", "okay"):
            self.assertFalse(voice.transcript_fragment(said), said)

    def test_the_final_read_does_not_replace_real_rolling_words(self):
        self.assertEqual(voice.better_transcript("Q", "turn on the kitchen lights"),
                         "turn on the kitchen lights")
        self.assertEqual(voice.better_transcript("", "turn on the kitchen lights"),
                         "turn on the kitchen lights")
        self.assertEqual(voice.better_transcript("Play music.", "play music"),
                         "Play music.")
        self.assertEqual(voice.better_transcript("Stop.", "stop the music"),
                         "Stop.")
        self.assertEqual(voice.better_transcript("Play music.", ""),
                         "Play music.")


class AudioTests(unittest.TestCase):
    def test_rms(self):
        silence = struct.pack("<160h", *([0] * 160))
        self.assertEqual(voice.rms(silence), 0.0)
        loud = struct.pack("<160h", *([1000] * 160))
        self.assertAlmostEqual(voice.rms(loud), 1000.0, places=3)

    def test_speech_level_ignores_steady_hum(self):
        hum = struct.pack("<160h", *([1000] * 160))
        self.assertEqual(voice.speech_rms(hum), 0.0)
        alternating = struct.pack("<160h", *([1000, -1000] * 80))
        self.assertGreater(voice.speech_rms(alternating), 1000.0)

    def test_wav_header(self):
        wav = voice.wav_bytes(b"\x00\x01" * 100)
        self.assertEqual(len(wav), 44 + 200)
        self.assertEqual(wav[:4], b"RIFF")
        self.assertEqual(wav[8:12], b"WAVE")
        self.assertEqual(struct.unpack("<I", wav[4:8])[0], 36 + 200)
        self.assertEqual(struct.unpack("<I", wav[24:28])[0], voice.RATE)
        self.assertEqual(struct.unpack("<I", wav[40:44])[0], 200)


class MachineAudioTests(unittest.TestCase):
    @staticmethod
    def tone(level):
        amp = max(0, min(16000, int(round(level / 2.0))))
        if amp <= 0:
            return struct.pack("<160h", *([0] * 160))
        return struct.pack("<160h", *([amp, -amp] * 80))

    def test_envelope_lag_and_correlation(self):
        mon = [max(100.0, 800 + 400 * math.sin(i * 0.7)
                   + 300 * math.cos(i * 0.31)) for i in range(60)]
        mic = [0.0, 0.0, 0.0] + [0.4 * v for v in mon[:-3]]
        lag, corr = voice.best_envelope_lag(mic, mon, max_lag=10)
        self.assertEqual(lag, 3)
        self.assertGreater(corr, 0.9)

    def test_the_filter_suppresses_machine_playback_and_passes_voice(self):
        flt = voice.MachineAudioFilter(history=40, update_every=10)
        levels = [max(100.0, 800 + 400 * math.sin(i * 0.7)
                      + 300 * math.cos(i * 0.31)) for i in range(90)]
        for i in range(0, 60):
            bleed = levels[i - 3] * 0.4 if i >= 3 else 0.0
            flt.feed(self.tone(bleed), self.tone(levels[i]))
        self.assertTrue(flt.machine_only, "machine playback in the mic is suppressed")
        self.assertEqual(flt.lag, 3)
        self.assertGreater(flt.gain, 0.25)
        self.assertLess(flt.gain, 0.6)
        for i in range(60, 80):
            bleed = levels[i - 3] * 0.4 if i >= 3 else 0.0
            flt.feed(self.tone(bleed + 3000.0), self.tone(levels[i]))
        self.assertFalse(flt.machine_only, "the person speaking over it passes through")

    def test_silence_from_the_machine_does_not_suppress_voice(self):
        flt = voice.MachineAudioFilter(history=40, update_every=10)
        quiet = self.tone(0)
        loud = self.tone(2000)
        for _ in range(60):
            self.assertFalse(flt.feed(loud, quiet))

    def test_monitor_device_is_the_default_sink_monitor(self):
        def which(name):
            return "/usr/bin/" + name if name == "pactl" else None
        done = mock.Mock(returncode=0, stdout=b"alsa_output.pci.analog-stereo\n")
        with mock.patch.object(voice.shutil, "which", side_effect=which), \
                mock.patch.object(voice.subprocess, "run", return_value=done) as run:
            self.assertEqual(voice.monitor_device(),
                             "alsa_output.pci.analog-stereo.monitor")
            self.assertEqual(run.call_args[0][0], ["pactl", "get-default-sink"])

    def test_monitor_commands_name_a_house_stream(self):
        def which(name):
            return "/usr/bin/" + name if name in ("parec", "pw-record") else None
        with mock.patch.object(voice.shutil, "which", side_effect=which):
            cmds = voice.monitor_commands("sink.monitor")
        self.assertTrue(cmds)
        self.assertEqual(cmds[0][0], "parec")
        self.assertIn("--device=sink.monitor", cmds[0])
        self.assertIn("--client-name=jawn-voice-monitor", cmds[0])


class EchoCancelTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.old_state = os.environ.get("XDG_STATE_HOME")
        os.environ["XDG_STATE_HOME"] = os.path.join(self.tmp.name, "state")

    def tearDown(self):
        if self.old_state is None:
            os.environ.pop("XDG_STATE_HOME", None)
        else:
            os.environ["XDG_STATE_HOME"] = self.old_state
        self.tmp.cleanup()

    def test_start_loads_the_module_routes_streams_and_writes_the_marker(self):
        calls = []
        sources = {"mic-default"}

        def pactl(*args, timeout=3):
            calls.append(args)
            if args[:2] == ("load-module", "module-echo-cancel"):
                sources.add(voice.AEC_SOURCE)
                return "42"
            return ""

        def sinks():
            return ({"60": "master", "70": voice.AEC_SINK},
                    {"master": "60", voice.AEC_SINK: "70"})

        with mock.patch.object(voice, "_pactl", side_effect=pactl), \
                mock.patch.object(voice.shutil, "which",
                                  return_value="/usr/bin/pactl"), \
                mock.patch.object(voice, "_pactl_defaults",
                                  return_value=("master", "mic-default")), \
                mock.patch.object(voice, "_pactl_source_names",
                                  side_effect=lambda: set(sources)), \
                mock.patch.object(voice, "_pactl_sinks", side_effect=sinks), \
                mock.patch.object(voice, "_pactl_sink_inputs",
                                  return_value=[("11", "60"), ("12", "99")]):
            aec = voice.EchoCancel()
            self.assertTrue(aec.start("", ""))
        self.assertTrue(aec.active())
        self.assertTrue(os.path.isfile(voice.aec_state_path()))
        self.assertTrue(any(c[:2] == ("load-module", "module-echo-cancel")
                            and "source_master=mic-default" in c
                            and "sink_master=master" in c
                            and ("aec_args=" + voice.AEC_ARGS) in c
                            and voice.AEC_ARGS == "webrtc.mobile_mode=true"
                            for c in calls))
        self.assertIn(("move-sink-input", "11", voice.AEC_SINK), calls)
        self.assertNotIn(("move-sink-input", "12", voice.AEC_SINK), calls)

    def test_start_lowers_the_mic_gain_and_stop_restores_it(self):
        calls = []
        sources = {"mic-default"}

        def pactl(*args, timeout=3):
            calls.append(args)
            if args[:2] == ("load-module", "module-echo-cancel"):
                sources.add(voice.AEC_SOURCE)
                return "42"
            if args[:1] == ("get-source-volume",):
                return "Volume: front-left: 36700 / 56% / -15.11 dB"
            return ""

        with mock.patch.object(voice, "_pactl", side_effect=pactl), \
                mock.patch.object(voice.shutil, "which",
                                  return_value="/usr/bin/pactl"), \
                mock.patch.object(voice, "_pactl_defaults",
                                  return_value=("master", "mic-default")), \
                mock.patch.object(voice, "_pactl_source_names",
                                  side_effect=lambda: set(sources)), \
                mock.patch.object(voice, "_pactl_sinks",
                                  return_value=({"60": "master", "70": voice.AEC_SINK},
                                                {"master": "60", voice.AEC_SINK: "70"})), \
                mock.patch.object(voice, "_pactl_sink_inputs", return_value=[]):
            aec = voice.EchoCancel()
            self.assertTrue(aec.start("", ""))
            self.assertIn(("set-source-volume", "mic-default", "30%"), calls)
            self.assertEqual(aec.source_volume, 56)
            aec.stop()
        self.assertIn(("set-source-volume", "mic-default", "56%"), calls)
        self.assertFalse(aec.active())

    def test_stop_moves_streams_back_and_unloads_the_module(self):
        calls = []

        def pactl(*args, timeout=3):
            calls.append(args)
            return ""

        aec = voice.EchoCancel()
        aec.module = "42"
        aec.source = voice.AEC_SOURCE
        aec.sink = voice.AEC_SINK
        aec.master_sink = "master"
        with mock.patch.object(voice, "_pactl", side_effect=pactl), \
                mock.patch.object(voice, "_pactl_defaults",
                                  return_value=("master", "mic-default")), \
                mock.patch.object(voice, "_pactl_sinks",
                                  return_value=({"60": "master", "70": voice.AEC_SINK},
                                                {"master": "60", voice.AEC_SINK: "70"})), \
                mock.patch.object(voice, "_pactl_sink_inputs",
                                  return_value=[("11", "70"), ("12", "60")]):
            aec.stop()
        self.assertFalse(aec.active())
        self.assertIn(("move-sink-input", "11", "master"), calls)
        self.assertNotIn(("move-sink-input", "12", "master"), calls)
        self.assertIn(("unload-module", "42"), calls)
        self.assertFalse(os.path.exists(voice.aec_state_path()))

    def test_recover_restores_streams_and_unloads_the_marked_module(self):
        os.makedirs(os.path.dirname(voice.aec_state_path()), exist_ok=True)
        with open(voice.aec_state_path(), "w", encoding="utf-8") as fh:
            json.dump({"module": "77", "sink": voice.AEC_SINK,
                       "master_sink": "master",
                       "master_source": "mic-default",
                       "source_volume": 56}, fh)
        calls = []

        def pactl(*args, timeout=3):
            calls.append(args)
            if args[:3] == ("list", "short", "modules"):
                return "77 module-echo-cancel source_name=" + voice.AEC_SOURCE
            return ""

        with mock.patch.object(voice, "_pactl", side_effect=pactl), \
                mock.patch.object(voice, "_pactl_defaults",
                                  return_value=("master", "mic-default")), \
                mock.patch.object(voice, "_pactl_sinks",
                                  return_value=({"60": "master", "70": voice.AEC_SINK},
                                                {"master": "60", voice.AEC_SINK: "70"})), \
                mock.patch.object(voice, "_pactl_source_names",
                                  return_value={"mic-default"}), \
                mock.patch.object(voice, "_pactl_sink_inputs",
                                  return_value=[("11", voice.AEC_SINK), ("12", "60")]):
            aec = voice.EchoCancel()
            aec.recover()
        self.assertIn(("move-sink-input", "11", "master"), calls)
        self.assertIn(("set-source-volume", "mic-default", "56%"), calls)
        self.assertIn(("unload-module", "77"), calls)
        self.assertFalse(os.path.exists(voice.aec_state_path()))

    def test_check_restarts_when_the_default_sink_or_source_changes(self):
        aec = voice.EchoCancel()
        aec.module = "42"
        aec.source = voice.AEC_SOURCE
        aec.master_sink = "master"
        aec.master_source = "mic-default"
        aec.follow_default_source = True
        with mock.patch.object(voice, "_pactl_defaults",
                               return_value=("other", "mic-default")), \
                mock.patch.object(voice, "_pactl_source_names",
                                  return_value={voice.AEC_SOURCE}), \
                mock.patch.object(aec, "sync_streams") as sync:
            self.assertFalse(aec.check())
            sync.assert_not_called()
        with mock.patch.object(voice, "_pactl_defaults",
                               return_value=("master", "other-mic")), \
                mock.patch.object(voice, "_pactl_source_names",
                                  return_value={voice.AEC_SOURCE}), \
                mock.patch.object(aec, "sync_streams") as sync:
            self.assertFalse(aec.check())
            sync.assert_not_called()
        with mock.patch.object(voice, "_pactl_defaults",
                               return_value=("master", "mic-default")), \
                mock.patch.object(voice, "_pactl_source_names",
                                  return_value={voice.AEC_SOURCE}), \
                mock.patch.object(aec, "sync_streams") as sync:
            self.assertTrue(aec.check())
            sync.assert_called_once_with(force=True)

    def test_a_named_microphone_does_not_follow_default_source_changes(self):
        aec = voice.EchoCancel()
        with mock.patch.object(voice.shutil, "which",
                               return_value="/usr/bin/pactl"), \
                mock.patch.object(voice, "_pactl_source_names",
                                  return_value={"usb-mic", "alsa-mic"}), \
                mock.patch.object(voice, "_pactl_defaults",
                                  return_value=("master", "alsa-mic")):
            source, follow, sink, default = aec._desired("usb-mic", "usb-mic")
        self.assertEqual(source, "usb-mic")
        self.assertFalse(follow)
        self.assertEqual(sink, "master")
        self.assertEqual(default, "alsa-mic")


class ModelChoiceTests(unittest.TestCase):
    def test_selected_model_is_read(self):
        html = """<select id="help_model" class="x">
            <option value="">Choose a model…</option>
            <option value="deepseek">DeepSeek</option>
            <option value="local-fast" selected>Local fast</option>
        </select>"""
        self.assertEqual(voice.parse_help_model(html), "local-fast")

    def test_no_selection(self):
        html = '<select id="help_model"><option value="a">A</option></select>'
        self.assertEqual(voice.parse_help_model(html), "")

    def test_missing_control(self):
        self.assertEqual(voice.parse_help_model("<html></html>"), "")


class SettingsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.old = {k: os.environ.get(k) for k in
                    ("XDG_CONFIG_HOME", "XDG_STATE_HOME")}
        os.environ["XDG_CONFIG_HOME"] = os.path.join(self.tmp.name, "config")
        os.environ["XDG_STATE_HOME"] = os.path.join(self.tmp.name, "state")

    def tearDown(self):
        for key, value in self.old.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value
        self.tmp.cleanup()

    def test_defaults_and_roundtrip(self):
        settings = voice.load_settings()
        self.assertFalse(settings["enabled"])
        self.assertEqual(settings["mode"], "hey_jawn")
        self.assertFalse(settings["only_me"])
        settings["enabled"] = True
        settings["mode"] = "vad"
        voice.save_settings(settings)
        again = voice.load_settings()
        self.assertTrue(again["enabled"])
        self.assertEqual(again["mode"], "vad")
        mode = oct(os.stat(voice.settings_path()).st_mode & 0o777)
        self.assertEqual(mode, "0o600")

    def test_unknown_keys_are_ignored(self):
        os.makedirs(os.path.dirname(voice.settings_path()), exist_ok=True)
        with open(voice.settings_path(), "w", encoding="utf-8") as fh:
            json.dump({"enabled": True, "nonsense": 1}, fh)
        settings = voice.load_settings()
        self.assertTrue(settings["enabled"])
        self.assertNotIn("nonsense", settings)


class EndpointTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.old_state = os.environ.get("XDG_STATE_HOME")
        self.old_config = os.environ.get("XDG_CONFIG_HOME")
        os.environ["XDG_STATE_HOME"] = os.path.join(self.tmp.name, "state")
        os.environ["XDG_CONFIG_HOME"] = os.path.join(self.tmp.name, "config")
        self.daemon = voice.Daemon()
        self.daemon.settings = dict(voice.DEFAULTS)

        class ClaimClient:
            def post_form(self, path, data=None, timeout=None):
                return {"ok": 1, "decision": "go", "holder": data.get("device", "")}

        self.daemon.claim_client = ClaimClient()

    def tearDown(self):
        for key, value in (("XDG_STATE_HOME", self.old_state),
                           ("XDG_CONFIG_HOME", self.old_config)):
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value
        self.tmp.cleanup()

    def test_speech_threshold_tracks_the_room(self):
        self.daemon.floor = 450.0
        self.assertTrue(self.daemon._speech(2000))
        self.assertFalse(self.daemon._speech(900))

    def test_aec_speech_threshold_follows_the_lower_mic_gain(self):
        class Aec:
            def active(self):
                return True

        self.daemon.aec = Aec()
        self.daemon.floor = 10.0
        self.assertTrue(self.daemon._speech(300))
        self.assertFalse(self.daemon._speech(100))

    def test_aec_capture_does_not_cut_off_moderate_speech(self):
        class Aec:
            def active(self):
                return True

        self.daemon.aec = Aec()
        self.daemon.floor = 10.0
        self.daemon.settings["notify"] = 0
        self.daemon.settings["silence_ms"] = 200
        self.daemon.settings["max_utterance_ms"] = 5000
        now = [1000.0]
        frame = b"\x00" * voice.FRAME_BYTES
        with mock.patch.object(voice.time, "monotonic",
                               side_effect=lambda: now[0]), \
                mock.patch.object(self.daemon, "_partial_kick"), \
                mock.patch.object(self.daemon, "_finish_capture") as done:
            self.daemon._start_capture_buffer("vad")
            for _ in range(120):
                now[0] += 0.01
                self.daemon._capture_frame(frame, 300.0)
        done.assert_not_called()
        self.assertTrue(self.daemon.capture_speech)
        self.assertEqual(self.daemon.capture_silence, 0.0)

    def test_the_floor_follows_down_and_climbs_slowly(self):
        self.daemon.floor = 300.0
        self.daemon._learn_floor(80)
        self.assertLess(self.daemon.floor, 300.0)
        self.assertGreater(self.daemon.floor, 80.0)
        for _ in range(60):
            self.daemon._learn_floor(80)
        self.assertLess(self.daemon.floor, 90.0)
        self.daemon._learn_floor(1000)
        self.assertLess(self.daemon.floor, 100.0)

    def test_vad_and_follow_captures_count_short_speech_at_once(self):
        self.daemon.settings["notify"] = 0
        self.daemon.floor = 450.0
        now = [1000.0]
        with mock.patch.object(voice.time, "monotonic", side_effect=lambda: now[0]), \
                mock.patch.object(self.daemon, "_partial_kick"):
            self.daemon.settings["mode"] = "vad"
            self.daemon._start_capture("wake")
            self.assertEqual(self.daemon.capture_phrase_until,
                             self.daemon.capture_started)
            now[0] = 1000.05
            self.daemon._capture_frame(b"\x00" * voice.FRAME_BYTES, 2000.0)
            self.assertTrue(self.daemon.capture_speech)
            self.daemon._cancel_capture()
            self.daemon.settings["mode"] = "hey_jawn"
            self.daemon._start_capture("follow")
            self.assertEqual(self.daemon.capture_phrase_until,
                             self.daemon.capture_started)
            now[0] = 1000.10
            self.daemon._capture_frame(b"\x00" * voice.FRAME_BYTES, 2000.0)
            self.assertTrue(self.daemon.capture_speech)
            self.daemon._cancel_capture()

    def test_a_noisy_room_still_ends_the_capture_on_silence(self):
        self.daemon.settings["notify"] = 0
        self.daemon.settings["silence_ms"] = 200
        self.daemon.settings["max_utterance_ms"] = 2000
        self.daemon.floor = 450.0
        now = [1000.0]
        with mock.patch.object(voice.time, "monotonic", side_effect=lambda: now[0]), \
                mock.patch.object(self.daemon, "_turn") as turn:
            self.daemon._start_capture("wake")
            now[0] = 1000.95
            for _ in range(10):
                now[0] += 0.01
                self.daemon._capture_frame(b"\x00" * voice.FRAME_BYTES, 2000.0)
            for _ in range(25):
                if self.daemon.capture is None:
                    break
                now[0] += 0.01
                self.daemon._capture_frame(b"\x00" * voice.FRAME_BYTES, 500.0)
            for _ in range(50):
                if turn.called:
                    break
                time.sleep(0.01)
            turn.assert_called_once()
        self.assertIsNone(self.daemon.capture)

    def test_capture_includes_the_pre_roll(self):
        self.daemon.settings["silence_ms"] = 800
        frame = struct.pack("<160h", *([0] * 160))
        self.daemon._remember(frame)
        self.daemon._start_capture("wake")
        self.assertEqual(bytes(self.daemon.capture), frame)

    def test_a_wake_event_opens_a_capture(self):
        class Gate:
            events = [200]
            prob = 200

            def feed(self, frame):
                return True

            def alive(self):
                return True

        self.daemon.gate = Gate()
        self.daemon.floor = 10.0
        self.daemon.settings["duck"] = 0
        self.daemon.settings["notify"] = 0
        frame = struct.pack("<160h", *([0] * 160))
        with mock.patch.object(self.daemon, "_request_speech_mute") as muted:
            self.daemon._on_frame(frame)
            muted.assert_called_once()
        self.assertIsNotNone(self.daemon.capture)

    def test_a_failed_listen_sets_the_red_ring_timestamp(self):
        self.daemon.settings["notify"] = 0
        with mock.patch.object(self.daemon, "_unduck"), \
                mock.patch.object(self.daemon, "_notice") as notice:
            self.daemon._cancel_capture("I did not hear anything.")
        self.assertEqual(self.daemon.state.get("error"),
                         "I did not hear anything.")
        self.assertGreater(self.daemon.state.get("error_at") or 0, 0)
        notice.assert_any_call("error", "I did not hear anything.",
                               persistent=False)

    def test_a_new_wake_clears_the_failed_ring(self):
        self.daemon.settings["notify"] = 0
        self.daemon._publish(error="I did not hear anything.")
        self.assertGreater(self.daemon.state.get("error_at") or 0, 0)
        with mock.patch.object(self.daemon, "_duck"), \
                mock.patch.object(self.daemon, "_notice"), \
                mock.patch.object(self.daemon, "_claim_wake"):
            self.daemon._start_wake_capture(200)
        self.assertEqual(self.daemon.state.get("error"), "")
        self.assertEqual(self.daemon.state.get("error_at"), 0)

    def test_a_guide_error_turns_the_ring_red(self):
        self.daemon.settings["notify"] = 0
        self.daemon.settings["speak"] = 0
        self.daemon.settings["follow_up"] = 0
        self.daemon.settings["enabled"] = 0
        self.daemon.partial_text = "what time is it"
        self.daemon.partial_done_at = time.monotonic()
        self.daemon.partial_audio_s = 2.0
        with mock.patch.object(self.daemon, "_ask",
                               return_value={"text": "No model is selected.",
                                             "kind": "error"}), \
                mock.patch.object(self.daemon, "_notice") as notice:
            self.daemon._turn(b"\x00\x00" * (voice.RATE * 2), 0)
        notice.assert_any_call("error", "No model is selected.",
                               persistent=False)
        self.assertEqual(self.daemon.state.get("error"),
                         "No model is selected.")
        self.assertGreater(self.daemon.state.get("error_at") or 0, 0)

    def test_aec_residual_below_the_gate_floor_is_silenced(self):
        class Aec:
            def active(self):
                return True

        class Gate:
            events = []
            prob = 0
            fed = []

            def feed(self, frame):
                self.fed.append(bytes(frame))
                return True

            def alive(self):
                return True

        gate = Gate()
        self.daemon.aec = Aec()
        self.daemon.gate = gate
        self.daemon.settings["notify"] = 0
        quiet = struct.pack("<160h", *([10, -10] * 80))
        loud = struct.pack("<160h", *([1000, -1000] * 80))
        self.daemon._on_frame(quiet, None)
        self.assertEqual(gate.fed[-1], voice.SILENCE_FRAME)
        self.daemon._on_frame(loud, None)
        self.assertEqual(gate.fed[-1], loud)

    def test_aec_does_not_silence_a_capture_in_progress(self):
        class Aec:
            def active(self):
                return True

        class Gate:
            events = []
            prob = 0
            fed = []

            def feed(self, frame):
                self.fed.append(bytes(frame))
                return True

            def alive(self):
                return True

        gate = Gate()
        self.daemon.aec = Aec()
        self.daemon.gate = gate
        self.daemon.settings["notify"] = 0
        self.daemon.settings["duck"] = 0
        self.daemon.settings["mode"] = "vad"
        quiet = struct.pack("<160h", *([10, -10] * 80))
        loud = struct.pack("<160h", *([1000, -1000] * 80))
        self.daemon._start_capture("wake")
        self.daemon._on_frame(quiet, None)
        self.assertEqual(gate.fed[-1], quiet)
        self.assertIn(quiet, bytes(self.daemon.capture))
        self.daemon._on_frame(loud, None)
        self.assertTrue(self.daemon.capture_speech)

    def test_a_delayed_wake_event_survives_the_level_gate(self):
        class Aec:
            def active(self):
                return True

        class Gate:
            events = []
            prob = 0
            fed = []

            def feed(self, frame):
                self.fed.append(bytes(frame))
                return True

            def alive(self):
                return True

        gate = Gate()
        self.daemon.aec = Aec()
        self.daemon.gate = gate
        self.daemon.settings["notify"] = 0
        self.daemon.settings["duck"] = 0
        quiet = struct.pack("<160h", *([10, -10] * 80))
        loud = struct.pack("<160h", *([1000, -1000] * 80))
        with mock.patch.object(voice.time, "monotonic", return_value=100.0), \
                mock.patch.object(self.daemon, "_request_speech_mute"), \
                mock.patch.object(self.daemon, "_claim_wake"):
            self.daemon._on_frame(loud, None)
            gate.events = [250]
            self.daemon._on_frame(quiet, None)
        self.assertEqual(gate.fed[-1], voice.SILENCE_FRAME)
        self.assertIsNotNone(self.daemon.capture)

    def test_a_wake_event_from_residue_after_the_window_is_dropped(self):
        class Aec:
            def active(self):
                return True

        class Gate:
            events = []
            prob = 0

            def feed(self, frame):
                return True

            def alive(self):
                return True

        gate = Gate()
        self.daemon.aec = Aec()
        self.daemon.gate = gate
        self.daemon.settings["notify"] = 0
        self.daemon.floor = 100.0
        quiet = struct.pack("<160h", *([10, -10] * 80))
        gate.events = [250]
        with mock.patch.object(voice.time, "monotonic", return_value=100.0), \
                mock.patch.object(self.daemon, "_request_speech_mute") as muted:
            self.daemon._on_frame(quiet, None)
            muted.assert_not_called()
        self.assertIsNone(self.daemon.capture)

    def test_a_capture_with_no_speech_fails_with_nothing_heard(self):
        self.daemon.settings["notify"] = 0
        now = [1000.0]
        with mock.patch.object(voice.time, "monotonic", side_effect=lambda: now[0]), \
                mock.patch.object(self.daemon, "_cancel_capture") as cancel:
            self.daemon.claim_state = "granted"
            self.daemon._start_capture_buffer("wake")
            now[0] = 1003.0
            self.daemon._capture_frame(b"\x00" * voice.FRAME_BYTES, 100.0)
        cancel.assert_called_once_with("I did not hear anything.")

    def test_machine_only_frames_are_fed_to_the_gate_as_silence(self):
        class Gate:
            events = []
            prob = 0
            fed = []

            def feed(self, frame):
                self.fed.append(bytes(frame))
                return True

            def alive(self):
                return True

        gate = Gate()
        self.daemon.gate = gate
        self.daemon.settings["notify"] = 0
        self.daemon.machine_filter = mock.Mock()
        self.daemon.machine_filter.feed.return_value = True
        frame = struct.pack("<160h", *([1000, -1000] * 80))
        self.daemon._on_frame(frame, frame)
        self.daemon.machine_filter.feed.assert_called_once()
        self.assertEqual(gate.fed[-1], voice.SILENCE_FRAME)
        self.assertIsNone(self.daemon.capture)

    def test_engine_aec_keeps_the_wake_gate_open_while_music_plays(self):
        # The jawn-audio engine (or the WebRTC module) already echo-cancels the
        # microphone. While music plays, a late output-monitor frame must not
        # route the cleaned mic through the machine-only envelope filter and
        # feed the gate silence for the whole song: near-end speech has to keep
        # reaching the wake word helper.
        class Aec:
            def active(self):
                return True

        class Gate:
            prob = 200
            fed = []
            events = []

            def feed(self, frame):
                self.fed.append(bytes(frame))
                return True

            def alive(self):
                return True

        gate = Gate()
        gate.events = [250]
        self.daemon.aec = Aec()
        self.daemon.engine_aec = True
        self.daemon.gate = gate
        self.daemon.settings["notify"] = 0
        self.daemon.machine_filter = mock.Mock()
        # The fallback filter would call this loud music+voice "machine-only";
        # the echo-active path must not consult it at all.
        self.daemon.machine_filter.feed.return_value = True
        voice_frame = struct.pack("<160h", *([1000, -1000] * 80))
        music_frame = struct.pack("<160h", *([800, -800] * 80))
        with mock.patch.object(self.daemon, "_request_speech_mute"), \
                mock.patch.object(self.daemon, "_start_wake_capture") as start:
            self.daemon._on_frame(voice_frame, music_frame)
        self.daemon.machine_filter.feed.assert_not_called()
        self.assertEqual(gate.fed[-1], voice_frame)
        start.assert_called_once()

    def test_a_new_capture_clears_the_rolling_read(self):
        self.daemon.partial_text = "stale words"
        self.daemon.partial_done_at = 123.0
        frame = struct.pack("<160h", *([0] * 160))
        self.daemon._remember(frame)
        self.daemon._start_capture("wake")
        self.assertEqual(self.daemon.partial_text, "")
        self.assertEqual(self.daemon.partial_done_at, 0.0)

    def test_a_full_pause_read_is_the_turn_without_a_second_decode(self):
        class Client:
            def post_bytes(self, *args, **kwargs):
                raise AssertionError("the final decode should be skipped")

        self.daemon.client = Client()
        self.daemon.capture_silence = 1.0
        self.daemon.partial_text = "play the music"
        self.daemon.partial_done_at = time.monotonic()
        self.daemon.partial_audio_s = 2.0
        with mock.patch.object(self.daemon, "_ask", return_value="") as ask, \
                mock.patch.object(self.daemon, "_prosody_only") as prosody:
            self.daemon._turn(b"\x00\x00" * (voice.RATE * 2))
            ask.assert_called_once_with("play the music")
            prosody.assert_called_once()

    def test_the_only_me_gate_refuses_another_voice(self):
        class Client:
            def __init__(self):
                self.paths = []

            def post_bytes(self, path, body, timeout=None):
                self.paths.append(path)
                if "gate_only=1" in path:
                    return {"allowed": False, "reason": "below_threshold"}
                raise AssertionError("a refused voice must not start the turn")

            def reset_session(self):
                pass

        client = Client()
        self.daemon.client = client
        self.daemon.settings["only_me"] = True
        self.daemon.settings["notify"] = 0
        self.daemon.capture_silence = 1.0
        self.daemon.partial_text = "play the music"
        self.daemon.partial_done_at = time.monotonic()
        self.daemon.partial_audio_s = 2.0
        with mock.patch.object(self.daemon, "_ask") as ask, \
                mock.patch.object(self.daemon, "_prosody_only"):
            self.daemon._turn(b"\x00\x00" * (voice.RATE * 2))
            ask.assert_not_called()
        self.assertIn("/manager/help/listen?gate_only=1", client.paths[0])

    def test_the_only_me_gate_lets_the_owner_turn_through(self):
        class Client:
            def post_bytes(self, path, body, timeout=None):
                return {"allowed": True}

        self.daemon.client = Client()
        self.daemon.settings["only_me"] = True
        self.daemon.settings["notify"] = 0
        self.daemon.capture_silence = 1.0
        self.daemon.partial_text = "play the music"
        self.daemon.partial_done_at = time.monotonic()
        self.daemon.partial_audio_s = 2.0
        with mock.patch.object(self.daemon, "_ask", return_value="") as ask, \
                mock.patch.object(self.daemon, "_prosody_only"):
            self.daemon._turn(b"\x00\x00" * (voice.RATE * 2))
            ask.assert_called_once_with("play the music")

    def test_a_read_that_stops_before_the_last_word_is_not_the_turn(self):
        self.daemon.partial_text = "play the"
        self.daemon.partial_done_at = time.monotonic()
        self.daemon.partial_audio_s = 1.0
        self.assertEqual(self.daemon._latest_live(2.5, speech_s=2.0), "")

    def test_a_finished_capture_starts_one_turn(self):
        self.daemon.capture = bytearray(
            struct.pack("<160h", *([900] * 160)) * 30)
        self.daemon.capture_speech = True
        self.daemon.capture_silence = 1.0
        with mock.patch.object(self.daemon, "_turn") as turn:
            self.daemon._finish_capture()
            for _ in range(50):
                if turn.called:
                    break
                time.sleep(0.01)
            turn.assert_called_once()
        self.assertTrue(self.daemon.busy)

    def test_a_stale_session_is_reclaimed_before_the_turn_is_lost(self):
        class Client:
            def __init__(self):
                self.posts = 0
                self.resets = 0

            def post_bytes(self, path, body, timeout=None):
                self.posts += 1
                # The first answer is the gate page: the client could not parse
                # it as JSON and handed back None, as a restarted manager does.
                return None if self.posts == 1 else {"text": "hey jawn"}

            def reset_session(self):
                self.resets += 1

        client = Client()
        self.daemon.client = client
        self.daemon._turn(b"\x00\x00" * 800)
        self.assertEqual(client.resets, 1)
        self.assertEqual(client.posts, 2)
        self.assertTrue(self.daemon.conversation_active)

    def test_a_wake_event_interrupts_a_turn_in_progress(self):
        class Gate:
            events = [200]
            prob = 200

            def feed(self, frame):
                return True

            def alive(self):
                return True

        self.daemon.gate = Gate()
        self.daemon.floor = 10.0
        self.daemon.settings["duck"] = 0
        self.daemon.settings["notify"] = 0
        self.daemon.busy = True
        self.daemon.speaking = True
        self.daemon.turn_seq = 3
        cancel = threading.Event()
        self.daemon.speak_cancel = cancel
        frame = struct.pack("<160h", *([0] * 160))
        with mock.patch.object(self.daemon, "_request_speech_mute") as muted:
            self.daemon._on_frame(frame)
            muted.assert_called_once()
        self.assertIsNotNone(self.daemon.capture)
        self.assertFalse(self.daemon.busy)
        self.assertFalse(self.daemon.speaking)
        self.assertTrue(cancel.is_set())
        self.assertEqual(self.daemon.turn_seq, 4)


class ClaimTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.old_state = os.environ.get("XDG_STATE_HOME")
        self.old_config = os.environ.get("XDG_CONFIG_HOME")
        os.environ["XDG_STATE_HOME"] = os.path.join(self.tmp.name, "state")
        os.environ["XDG_CONFIG_HOME"] = os.path.join(self.tmp.name, "config")
        self.daemon = voice.Daemon()
        self.daemon.settings = dict(voice.DEFAULTS)
        self.daemon.settings["notify"] = 0

    def tearDown(self):
        for key, value in (("XDG_STATE_HOME", self.old_state),
                           ("XDG_CONFIG_HOME", self.old_config)):
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value
        self.tmp.cleanup()

    def test_device_id_names_the_desktop(self):
        self.assertTrue(voice.desktop_device_id().startswith("desktop-"))

    def test_a_stored_preference_survives_load_settings(self):
        voice.save_settings({"preference": "avoid"})
        self.assertEqual(voice.load_settings().get("preference"), "avoid")
        self.assertEqual(voice.DEFAULTS.get("preference"), "auto")

    def test_ui_focus_follows_the_page_heartbeat(self):
        state = os.path.join(os.environ["XDG_STATE_HOME"], "jawnos")
        os.makedirs(state, exist_ok=True)
        layout_path = os.path.join(state, "voice-widget-layout.json")
        beat_path = os.path.join(state, "voice-widget-layout.beat")
        # A fresh beat beats a stale layout `at` stamp.
        with open(layout_path, "w", encoding="utf-8") as fh:
            json.dump({"focused": True, "at": 1000}, fh)
        with open(beat_path, "w", encoding="utf-8") as fh:
            fh.write(str(int(time.time())))
        self.assertTrue(voice.ui_focused())
        # A stale beat is ignored even when the layout still says focused.
        with open(beat_path, "w", encoding="utf-8") as fh:
            fh.write(str(int(time.time() - 1000)))
        self.assertFalse(voice.ui_focused(), "a stale page heartbeat is ignored")
        # A fresh beat does not resurrect a layout that says the page is away.
        with open(layout_path, "w", encoding="utf-8") as fh:
            json.dump({"focused": False, "at": int(time.time() * 1000)}, fh)
        with open(beat_path, "w", encoding="utf-8") as fh:
            fh.write(str(int(time.time())))
        self.assertFalse(voice.ui_focused())

    def test_ui_focus_comes_from_the_page_layout(self):
        path = os.path.join(os.environ["XDG_STATE_HOME"], "jawnos",
                            "voice-widget-layout.json")
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as fh:
            json.dump({"focused": True, "at": int(time.time() * 1000)}, fh)
        self.assertTrue(voice.ui_focused())
        with open(path, "w", encoding="utf-8") as fh:
            json.dump({"focused": False, "at": int(time.time() * 1000)}, fh)
        self.assertFalse(voice.ui_focused())
        with open(path, "w", encoding="utf-8") as fh:
            json.dump({"focused": True, "at": 1000}, fh)
        self.assertFalse(voice.ui_focused(), "a stale layout is ignored")

    def test_a_claim_sends_the_ranking_fields_and_reads_the_decision(self):
        seen = {}

        class ClaimClient:
            def post_form(self, path, data=None, timeout=None):
                seen.update(data or {})
                return {"ok": 1, "decision": "yield", "holder": "deck-1"}

        self.daemon.claim_client = ClaimClient()
        self.daemon.claim_gen = 7
        self.daemon.capture = bytearray()
        self.daemon.settings["preference"] = "prefer"
        with mock.patch.object(voice, "ui_focused", return_value=True):
            self.daemon._claim_wake(7, 204, 800.0, 80.0)
        self.assertEqual(seen.get("kind"), "desktop")
        self.assertEqual(seen.get("device"), voice.desktop_device_id())
        self.assertEqual(seen.get("ui_focused"), "1")
        self.assertEqual(seen.get("confidence"), "0.800")
        self.assertEqual(seen.get("snr"), "10.00")
        self.assertEqual(seen.get("preference"), "prefer")
        decision, answer, gen = self.daemon.claim_result
        self.assertEqual(decision, "yield")
        self.assertEqual(answer.get("holder"), "deck-1")
        self.assertEqual(gen, 7)

    def test_a_wake_announces_before_the_claim_resolves(self):
        with mock.patch.object(self.daemon, "_claim_wake"), \
                mock.patch.object(self.daemon, "_duck") as duck, \
                mock.patch.object(self.daemon, "_notice") as notice, \
                mock.patch.object(self.daemon, "_publish") as publish:
            self.daemon._start_wake_capture(200)
            duck.assert_called_once()
            notice.assert_called_once_with("wake", "Listening…", persistent=True)
            publish.assert_called_once()
            self.assertEqual(self.daemon.claim_state, "pending")
            self.assertIsNotNone(self.daemon.capture)

    def test_a_yielded_claim_drops_the_capture_and_clears_the_ring(self):
        self.daemon._start_capture_buffer("wake")
        self.daemon.claim_state = "pending"
        self.daemon.claim_gen = 1
        with mock.patch.object(self.daemon, "_unduck") as unduck, \
                mock.patch.object(self.daemon, "_notice") as notice, \
                mock.patch.object(self.daemon, "_publish") as publish:
            self.daemon._apply_claim("yield", {"holder": "deck-1"}, 1)
            self.assertIsNone(self.daemon.capture)
            unduck.assert_called_once()
            notice.assert_called_once()
            publish.assert_called_once()
            self.assertEqual(self.daemon.claim_state, "yielded")

    def test_a_granted_claim_keeps_the_announced_capture(self):
        self.daemon._start_capture_buffer("wake")
        self.daemon.claim_state = "pending"
        self.daemon.claim_gen = 1
        with mock.patch.object(self.daemon, "_duck") as duck, \
                mock.patch.object(self.daemon, "_notice") as notice, \
                mock.patch.object(self.daemon, "_publish") as publish:
            self.daemon._apply_claim("go", {}, 1)
            duck.assert_not_called()
            notice.assert_not_called()
            publish.assert_not_called()
            self.assertEqual(self.daemon.claim_state, "granted")
            self.assertIsNotNone(self.daemon.capture)

    def test_a_pending_claim_holds_a_finished_capture_until_it_resolves(self):
        self.daemon._start_capture_buffer("wake")
        self.daemon.capture = bytearray(voice.wav_bytes(b"\x00\x01" * 5000))
        self.daemon.capture_speech = True
        self.daemon.claim_state = "pending"
        self.daemon.claim_gen = 1
        with mock.patch.object(self.daemon, "_turn") as turn:
            self.daemon._finish_capture()
            self.assertIsNotNone(self.daemon.capture)
            self.assertTrue(self.daemon.claim_wait_finish)
            turn.assert_not_called()
            with mock.patch.object(self.daemon, "_duck"), \
                    mock.patch.object(self.daemon, "_notice"):
                self.daemon._apply_claim("go", {}, 1)
            for _ in range(50):
                if turn.called:
                    break
                time.sleep(0.01)
            turn.assert_called_once()

    def test_the_ask_carries_the_device_and_stops_on_yield(self):
        seen = {}

        class Client:
            def post_form(self, path, data=None, timeout=None):
                seen.update(data or {})
                return {"ok": 1, "yielded": 1, "holder": "deck-1"}

        self.daemon.client = Client()
        with mock.patch.object(self.daemon, "_ask_help") as help_ask:
            result = self.daemon._ask("what time is it")
            help_ask.assert_not_called()
        self.assertTrue(result.get("yielded"))
        self.assertEqual(seen.get("device"), voice.desktop_device_id())
        self.assertIn("group", seen)

    def test_a_superseded_turn_is_silent(self):
        self.daemon.settings["speak"] = 1
        self.daemon.turn_seq = 5
        with mock.patch.object(voice, "Speaker") as speaker:
            self.daemon._say("old answer", seq=4)
            speaker.assert_not_called()

    def _turn_with_kind(self, kind, text="Done."):
        self.daemon.settings["notify"] = 0
        self.daemon.settings["speak"] = 1
        self.daemon.settings["follow_up"] = 0
        self.daemon.settings["enabled"] = 0
        self.daemon.partial_text = "play music"
        self.daemon.partial_done_at = time.monotonic()
        self.daemon.partial_audio_s = 2.0
        with mock.patch.object(self.daemon, "_ask",
                               return_value={"text": text, "kind": kind}), \
                mock.patch.object(self.daemon, "_say") as say, \
                mock.patch.object(self.daemon, "_notice"), \
                mock.patch.object(self.daemon, "_publish"):
            self.daemon._turn(b"\x00\x00" * (voice.RATE * 2), 0)
        return say

    def test_action_confirmations_are_silent_by_default(self):
        self.daemon.speech_kinds = dict(voice.SPEECH_DEFAULT_KINDS)
        say = self._turn_with_kind("action", "Playing something.")
        say.assert_not_called()
        self.assertEqual(self.daemon.last_reply, "Playing something.")

    def test_answers_are_spoken(self):
        self.daemon.speech_kinds = dict(voice.SPEECH_DEFAULT_KINDS)
        say = self._turn_with_kind("answer", "It is sunny.")
        say.assert_called_once_with("It is sunny.", 0)

    def test_mute_cancels_the_current_speaker_without_dropping_the_turn(self):
        cancel = threading.Event()
        self.daemon.speaking = True
        self.daemon.speak_cancel = cancel
        self.daemon.turn_seq = 7
        with mock.patch.object(self.daemon, "_publish") as published:
            self.daemon._mute_speech()
            published.assert_called()
        self.assertTrue(cancel.is_set())
        self.assertFalse(self.daemon.speaking)
        self.assertIsNone(self.daemon.speak_cancel)
        self.assertEqual(self.daemon.turn_seq, 7)

    def test_the_mute_token_stops_the_desktop_speaker(self):
        os.makedirs(os.path.dirname(voice.mute_path()), exist_ok=True)
        with open(voice.mute_path(), "w", encoding="utf-8") as fh:
            fh.write("token-new\n")
        self.daemon.mute_token = "token-old"
        with mock.patch.object(self.daemon, "_mute_speech") as muted:
            self.daemon._poll_mute_signal()
            muted.assert_called_once()
        self.assertEqual(self.daemon.mute_token, "token-new")
        with mock.patch.object(self.daemon, "_mute_speech") as muted:
            self.daemon._poll_mute_signal()
            muted.assert_not_called()

    def test_the_response_type_table_is_read_from_the_server(self):
        class Client:
            def post_form(self, path, data=None, timeout=None):
                return {
                    "ok": 1, "handled": 1, "said": "Playing something.",
                    "action": "play_music", "kind": "action",
                    "kinds": {"answer": 1, "action": 0, "question": 1, "error": 1},
                }

            def reset_session(self):
                pass

        self.daemon.client = Client()
        got = self.daemon._ask("play something")
        self.assertEqual(got, {"text": "Playing something.", "kind": "action"})
        self.assertEqual(self.daemon.speech_kinds["action"], 0)
        self.assertTrue(self.daemon.speech_kinds["answer"])
        self.assertFalse(voice.speech_kind_allowed(self.daemon.speech_kinds, "action"))
        self.assertTrue(voice.speech_kind_allowed(self.daemon.speech_kinds, "answer"))


    def test_the_guide_fallback_asks_a_plain_question(self):
        # The spoken brain did not claim the question: the fallback must ask the
        # Guide's plain question route, not the acting loop whose actions this
        # daemon cannot run (that left a guide_turn open with no outcome).
        class Client:
            def __init__(self):
                self.calls = []

            def post_form(self, path, form, timeout=None):
                self.calls.append((path, form, timeout))
                return {"answer": "It is five o'clock.", "turn": "t-1"}

        client = Client()
        self.daemon.client = client
        with mock.patch.object(self.daemon, "_help_model", return_value="guide-model"):
            said = self.daemon._ask_help("what time is it")
        self.assertEqual(said, {"text": "It is five o'clock.", "kind": "answer"})
        self.assertEqual(len(client.calls), 1)
        path, form, timeout = client.calls[0]
        self.assertEqual(path, "/manager/help/ask")
        self.assertEqual(form.get("question"), "what time is it")
        self.assertNotIn("transcript", form)
        self.assertEqual(form.get("model"), "guide-model")
        self.assertEqual(form.get("conversation"), "thejawn_bubble")
        self.assertEqual(timeout, 120)

    def test_the_guide_fallback_reports_an_error_and_empty_answer(self):
        class Client:
            def __init__(self, answer):
                self.answer = answer
                self.calls = 0

            def post_form(self, path, form, timeout=None):
                self.calls += 1
                return self.answer

        self.daemon.client = Client({"error": "no model"})
        with mock.patch.object(self.daemon, "_help_model", return_value="m"):
            self.assertEqual(self.daemon._ask_help("hello"),
                             {"text": "no model", "kind": "error"})
        self.daemon.client = Client({"answer": ""})
        with mock.patch.object(self.daemon, "_help_model", return_value="m"):
            self.assertEqual(self.daemon._ask_help("hello"),
                             {"text": "", "kind": "answer"})


class EngineTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.old = {k: os.environ.get(k) for k in
                    ("JAWNOS_AUDIO_SOCKET", "XDG_STATE_HOME", "XDG_CONFIG_HOME")}
        self.sock_path = os.path.join(self.tmp.name, "audio.sock")
        os.environ["JAWNOS_AUDIO_SOCKET"] = self.sock_path
        os.environ["XDG_STATE_HOME"] = os.path.join(self.tmp.name, "state")
        os.environ["XDG_CONFIG_HOME"] = os.path.join(self.tmp.name, "config")

    def tearDown(self):
        for key, value in self.old.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value
        self.tmp.cleanup()

    def _serve(self, payload):
        try:
            os.unlink(self.sock_path)
        except OSError:
            pass
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(self.sock_path)
        server.listen(1)
        self.seen = b""

        def work():
            try:
                conn, _ = server.accept()
                self.seen = conn.recv(4096)
                conn.sendall(json.dumps(payload).encode() + b"\n")
                conn.close()
            finally:
                server.close()

        thread = threading.Thread(target=work, daemon=True)
        thread.start()
        self.addCleanup(lambda: thread.join(timeout=2))
        return thread

    def test_the_patchbay_input_is_read(self):
        self._serve({"ok": True, "plan": {"mode": "playback", "inputs": [
            {"id": "mic", "node": "alsa_input.usb-Mic"},
            {"id": "guitar", "node": "alsa_input.usb-Guitar"},
        ]}})
        status = voice.audio_engine_status()
        self.assertTrue(status["ok"])
        self.assertEqual(voice.engine_input_node(status), "alsa_input.usb-Mic")
        summary = voice.engine_summary(status)
        self.assertEqual(voice.resolve_input({"input": "engine"}, summary),
                         "alsa_input.usb-Mic")

    def test_the_engine_voice_source_replaces_the_module_canceller(self):
        self._serve({"ok": True, "plan": {
            "inputs": [{"id": "mic", "node": "alsa_input.usb-Mic"}],
            "voice": "capturing",
            "voice_source": {"id": "laptop-voice", "node": "jawn_voice_aec.monitor"},
        }})
        status = voice.audio_engine_status()
        self.assertEqual(voice.engine_voice_node(status), "jawn_voice_aec.monitor")
        summary = voice.engine_summary(status)
        self.assertTrue(summary["aec"])
        self.assertEqual(voice.resolve_input({"input": "engine"}, summary),
                         "jawn_voice_aec.monitor")
        self.assertEqual(
            voice.resolve_input({"input": "engine", "filter_machine": 0}, summary),
            "alsa_input.usb-Mic")

    def test_the_system_default_follows_the_engine_voice_source(self):
        """With the engine owning the card its AEC node is the microphone.

        An ALSA duplex plan writes a WirePlumber rule that hides the card's
        PipeWire capture node, so the empty (system default) setting has no
        source to open; the engine's published node is the one that exists.
        A named source is still the person's choice, and with machine audio
        filtering off the setting stays the system default.
        """
        self._serve({"ok": True, "plan": {
            "inputs": [{"id": "laptop-voice", "node": "@DEFAULT_SOURCE@"}],
            "voice": "capturing",
            "voice_source": {"id": "laptop-voice",
                            "node": "jawn_voice_aec.monitor"},
        }})
        summary = voice.engine_summary(voice.audio_engine_status())
        self.assertEqual(voice.resolve_input({"input": ""}, summary),
                         "jawn_voice_aec.monitor")
        self.assertEqual(
            voice.resolve_input({"input": "", "filter_machine": 0}, summary),
            "")
        self.assertEqual(
            voice.resolve_input({"input": "alsa_input.usb-Mic"}, summary),
            "alsa_input.usb-Mic")
        self.assertEqual(voice.resolve_input({"input": ""}, {"ok": True}), "")

    def test_an_engine_voice_source_needs_capturing_and_a_node(self):
        self._serve({"ok": True, "plan": {
            "voice": "pending",
            "voice_source": {"id": "mic", "node": "jawn_voice_aec.monitor"},
        }})
        status = voice.audio_engine_status()
        self.assertEqual(voice.engine_voice_node(status), "")
        self._serve({"ok": True, "plan": {
            "voice": "capturing",
            "voice_source": {"id": "mic", "node": "@DEFAULT_SOURCE@"},
        }})
        status = voice.audio_engine_status()
        self.assertEqual(voice.engine_voice_node(status), "")

    def test_the_engine_canceller_stacks_a_webrtc_residual_stage(self):
        daemon = voice.Daemon()
        daemon.settings = dict(voice.DEFAULTS)
        daemon.settings["input"] = "engine"
        daemon.engine = {"ok": True, "input": "alsa_input.usb-Mic",
                         "aec": True, "aec_node": "jawn_voice_aec.monitor"}
        daemon.resolved_input = voice.resolve_input(daemon.settings, daemon.engine)
        with mock.patch.object(daemon.aec, "active", return_value=False), \
                mock.patch.object(daemon.aec, "start", return_value=True) as start, \
                mock.patch.object(voice, "_source_volume_percent", return_value=56), \
                mock.patch.object(voice, "_pactl_source_names",
                                  return_value={"alsa_input.usb-Mic"}), \
                mock.patch.object(voice, "_pactl") as pactl:
            daemon._ensure_aec()
            self.assertTrue(daemon.engine_aec)
            self.assertTrue(daemon._echo_active())
            start.assert_called_once_with("engine", "jawn_voice_aec.monitor",
                                          lower_source=False)
            self.assertEqual(daemon.resolved_input, "jawn_voice_aec.monitor")
            self.assertIn(mock.call("set-source-volume", "alsa_input.usb-Mic",
                                    "30%", timeout=2), pactl.call_args_list)
            daemon._stop_aec()
            self.assertIn(mock.call("set-source-volume", "alsa_input.usb-Mic",
                                    "56%", timeout=2), pactl.call_args_list)
            self.assertFalse(daemon.engine_aec)
            self.assertFalse(daemon._echo_active())

        daemon.engine = {"ok": True, "input": "alsa_input.usb-Mic",
                         "aec": False, "aec_node": ""}
        daemon.resolved_input = voice.resolve_input(daemon.settings, daemon.engine)
        with mock.patch.object(daemon.aec, "active", return_value=False), \
                mock.patch.object(daemon.aec, "start", return_value=True) as start:
            daemon._ensure_aec()
        self.assertFalse(daemon.engine_aec)
        start.assert_called_once_with("engine", "alsa_input.usb-Mic")

    def test_the_capture_stream_names_the_source_it_is_really_on(self):
        listing = (
            "Source Output #970528\n"
            "\tDriver: PipeWire\n"
            "\tSource: 970191\n"
            "\tProperties:\n"
            "\t\tapplication.name = \"jawn-voice\"\n"
            "\t\tmedia.name = \"jawn-voice\"\n"
            "\n"
            "Source Output #970201\n"
            "\tSource: 970168\n"
            "\tProperties:\n"
            "\t\tapplication.name = \"parec\"\n"
        )
        with mock.patch.object(voice, "_pactl", return_value=listing), \
                mock.patch.object(voice, "_pactl_sources_by_id",
                                  return_value={"970191": "jawn_voice_aec.monitor"}), \
                mock.patch.object(voice.shutil, "which", return_value="/usr/bin/pactl"):
            self.assertEqual(voice.capture_stream_source(),
                             "jawn_voice_aec.monitor")

    def test_a_moved_stream_is_reopened_on_its_source(self):
        """The engine recreating its voice sink moves parec to jawn_system."""
        daemon = voice.Daemon()
        daemon.resolved_input = "jawn_voice_aec.monitor"
        with mock.patch.object(daemon.aec, "active", return_value=False), \
                mock.patch.object(voice, "capture_stream_source",
                                  return_value="jawn_system.monitor"), \
                mock.patch.object(daemon, "_close_audio") as closed:
            self.assertTrue(daemon._reopen_if_mic_moved(
                daemon.mic_source_at + voice.MIC_SOURCE_CHECK_SECONDS))
        closed.assert_called_once_with()

    def test_a_stream_on_its_own_source_stays_open(self):
        daemon = voice.Daemon()
        daemon.resolved_input = "jawn_voice_aec.monitor"
        with mock.patch.object(daemon.aec, "active", return_value=False), \
                mock.patch.object(voice, "capture_stream_source",
                                  return_value="jawn_voice_aec.monitor"), \
                mock.patch.object(daemon, "_close_audio") as closed:
            self.assertFalse(daemon._reopen_if_mic_moved(
                daemon.mic_source_at + voice.MIC_SOURCE_CHECK_SECONDS))
        closed.assert_not_called()

    def test_the_system_default_stream_is_not_checked(self):
        daemon = voice.Daemon()
        daemon.resolved_input = ""
        with mock.patch.object(daemon.aec, "active", return_value=False), \
                mock.patch.object(voice, "capture_stream_source") as source, \
                mock.patch.object(daemon, "_close_audio") as closed:
            self.assertFalse(daemon._reopen_if_mic_moved(
                daemon.mic_source_at + voice.MIC_SOURCE_CHECK_SECONDS))
        source.assert_not_called()
        closed.assert_not_called()

    def test_the_engine_summary_carries_its_card(self):
        self._serve({"ok": True, "backend": "alsa", "device": "hw:PCH,0",
                     "plan": {"mode": "duplex", "inputs": [
                         {"id": "laptop-voice", "node": "@DEFAULT_SOURCE@"}]}})
        summary = voice.engine_summary(voice.audio_engine_status())
        self.assertEqual(summary["backend"], "alsa")
        self.assertEqual(summary["device"], "hw:PCH,0")

    def test_alsa_capture_level_reads_and_sets_the_mixer(self):
        text = ("Simple mixer control 'Capture',0\n"
                "  Front Left: Capture 61 [97%] [28.50dB] [on]\n")
        with mock.patch.object(voice, "_amixer", return_value=text) as amixer:
            self.assertEqual(voice.alsa_capture_level("hw:PCH,0"), 61)
        amixer.assert_called_once_with("-D", "hw:PCH", "sget", "Capture")
        with mock.patch.object(voice, "_amixer") as amixer:
            self.assertTrue(voice.alsa_capture_set("hw:PCH,0", 47))
        amixer.assert_called_once_with("-D", "hw:PCH", "sset", "Capture", "47")

    def test_the_alsa_capture_is_lowered_and_restored(self):
        daemon = voice.Daemon()
        daemon.settings = dict(voice.DEFAULTS)
        daemon.settings["input"] = ""
        daemon.engine = {"ok": True, "input": "", "aec": True,
                         "aec_node": "jawn_voice_aec.monitor",
                         "backend": "alsa", "device": "hw:PCH,0"}
        daemon.resolved_input = "jawn_voice_aec.monitor"
        with mock.patch.object(daemon.aec, "active", return_value=False), \
                mock.patch.object(voice, "alsa_capture_level", return_value=61), \
                mock.patch.object(voice, "alsa_capture_set") as set_level:
            daemon._ensure_aec()
            self.assertTrue(daemon.engine_aec)
            set_level.assert_called_once_with(
                "hw:PCH,0", 61 - voice.ALSA_AEC_CAPTURE_STEPS)
            daemon._stop_aec()
        self.assertIn(mock.call("hw:PCH,0", 61), set_level.call_args_list)

    def test_a_capture_at_the_floor_is_not_lowered_deaf(self):
        daemon = voice.Daemon()
        daemon.settings = dict(voice.DEFAULTS)
        daemon.settings["input"] = ""
        daemon.engine = {"ok": True, "input": "", "aec": True,
                         "aec_node": "jawn_voice_aec.monitor",
                         "backend": "alsa", "device": "hw:PCH,0"}
        daemon.resolved_input = "jawn_voice_aec.monitor"
        with mock.patch.object(daemon.aec, "active", return_value=False), \
                mock.patch.object(voice, "alsa_capture_level", return_value=47), \
                mock.patch.object(voice, "alsa_capture_set") as set_level:
            daemon._ensure_aec()
            self.assertTrue(daemon.engine_aec)
            set_level.assert_not_called()
            self.assertIsNone(daemon.engine_mic_gain)
        with mock.patch.object(daemon.aec, "active", return_value=False), \
                mock.patch.object(voice, "alsa_capture_level", return_value=50), \
                mock.patch.object(voice, "alsa_capture_set") as set_level:
            daemon._engine_mic_lower("")
            set_level.assert_called_once_with(
                "hw:PCH,0", voice.ALSA_AEC_CAPTURE_FLOOR)
            daemon._engine_mic_restore()

    def test_a_crashed_alsa_listener_restores_the_capture(self):
        daemon = voice.Daemon()
        os.makedirs(os.path.dirname(voice.engine_mic_state_path()),
                    exist_ok=True)
        with open(voice.engine_mic_state_path(), "w", encoding="utf-8") as fh:
            json.dump({"kind": "card", "device": "hw:PCH,0", "capture": 61}, fh)
        with mock.patch.object(voice, "alsa_capture_set") as set_level:
            daemon._engine_mic_recover()
        set_level.assert_called_once_with("hw:PCH,0", 61)
        self.assertFalse(os.path.exists(voice.engine_mic_state_path()))

    def test_a_microphone_source_wins_over_the_guitar(self):
        self._serve({"ok": True, "plan": {"inputs": [
            {"id": "guitar", "node": "alsa_input.usb-Guitar"},
            {"id": "room_mic", "node": "alsa_input.usb-Mic"},
        ]}})
        status = voice.audio_engine_status()
        self.assertEqual(voice.engine_input_node(status), "alsa_input.usb-Mic")

    def test_the_default_source_alias_is_not_a_device(self):
        self._serve({"ok": True, "plan": {"inputs": [
            {"id": "mic", "node": "@DEFAULT_SOURCE@"},
        ]}})
        status = voice.audio_engine_status()
        self.assertEqual(voice.engine_input_node(status), "")
        self.assertEqual(voice.resolve_input({"input": "engine"},
                                              voice.engine_summary(status)), "")

    def test_no_engine_is_not_an_error(self):
        self.assertIsNone(voice.audio_engine_status(timeout=0.2))
        self.assertEqual(voice.engine_input_node(None), "")
        self.assertEqual(voice.resolve_input({"input": "engine"}), "")

    def test_the_status_read_is_marked_a_probe(self):
        """The widget's timer is not use of the audio engine.

        The engine renews a plan's capture lease on every command, so a
        background status poll that is not marked a probe keeps a `parec` open
        for as long as the desktop runs.
        """
        self._serve({"ok": True})
        voice.audio_engine_status()
        self.assertIn(b'"probe":1', self.seen)

    def test_state_roundtrip(self):
        voice.write_state({"running": True, "last_heard": "hello"})
        state = voice.read_state()
        self.assertTrue(state["running"])
        self.assertEqual(state["last_heard"], "hello")
        self.assertIn("updated", state)
        mode = oct(os.stat(voice.state_path()).st_mode & 0o777)
        self.assertEqual(mode, "0o600")


class CaptureCommandTests(unittest.TestCase):
    def test_parec_is_named_a_house_stream(self):
        """The chirp mesh only shares a microphone it can recognise as ours."""
        def which(name):
            return "/usr/bin/" + name if name == "parec" else None
        with mock.patch.object(voice.shutil, "which", side_effect=which):
            cmds = voice.capture_commands()
        self.assertTrue(cmds)
        self.assertEqual(cmds[0][0], "parec")
        self.assertIn("--client-name=jawn-voice", cmds[0])
        self.assertIn("--stream-name=jawn-voice", cmds[0])


class SpeakerTests(unittest.TestCase):
    def test_a_cancelled_speaker_does_not_play(self):
        speaker = voice.Speaker({"voice": ""}, mock.Mock())
        cancel = threading.Event()
        cancel.set()
        with mock.patch.object(speaker, "_piper", return_value="/opt/piper/piper"), \
                mock.patch.object(speaker, "_voice_model", return_value="/opt/voices/v.onnx"), \
                mock.patch.object(voice.subprocess, "run") as run, \
                mock.patch.object(voice, "play_bytes") as played:
            self.assertFalse(speaker.speak("The volume is at 30 percent.", cancel=cancel))
        self.assertFalse(run.called)
        self.assertFalse(played.called)

    def test_piper_reads_the_reply_from_stdin_without_the_old_quiet_flag(self):
        """The wheel's piper CLI speaks unknown options as text, so no -q.

        piper1-gpl parses with parse_known_args(): an unknown -q becomes the
        utterance, so the listener ignored the reply and said "-q" ("Q").
        The 2023 bundle's -q only quieted stderr, which speak() already drops.
        """
        speaker = voice.Speaker({"voice": ""}, mock.Mock())
        done = mock.Mock(returncode=0, stdout=b"PCM", stderr=b"")
        seen = {}

        def run(cmd, **kwargs):
            seen["cmd"] = list(cmd)
            seen["input"] = kwargs.get("input")
            return done

        with mock.patch.object(speaker, "_piper", return_value="/opt/piper/piper"), \
                mock.patch.object(speaker, "_voice_model", return_value="/opt/voices/v.onnx"), \
                mock.patch.object(speaker, "_model_rate", return_value=22050), \
                mock.patch.object(voice.subprocess, "run", side_effect=run), \
                mock.patch.object(voice, "play_bytes", return_value=True) as played:
            self.assertTrue(speaker.speak("The volume is at 30 percent."))
        self.assertEqual(seen["cmd"],
                         ["/opt/piper/piper", "--model", "/opt/voices/v.onnx",
                          "--output_raw"])
        self.assertNotIn("-q", seen["cmd"])
        self.assertEqual(seen["input"], b"The volume is at 30 percent.")
        self.assertTrue(played.called)


class ManagerClientHeaderTests(unittest.TestCase):
    def test_every_post_names_itself_an_xhr(self):
        """The manager's CSRF gate recognises only X-Requested-With: XMLHttpRequest.

        The listener is a cookie-authenticated client, not a browser page. The
        header is the app's same-origin proof, and a cross-origin page cannot
        set it without a preflight, so the gate can trust it.
        """
        client = usage.ManagerClient(jawn_dir=tempfile.mkdtemp())
        client._base = "https://127.0.0.1:3001"

        class Response:
            def __enter__(self):
                return self

            def __exit__(self, *exc):
                return False

            def read(self, limit=None):
                return b'{"ok": true}'

        seen = []

        class Opener:
            def open(self, request, timeout=None):
                seen.append(request)
                return Response()

        client._opener = Opener()
        self.assertEqual(client.post_form("/manager/help/listen", {"q": "hi"}),
                         {"ok": True})
        headers = {key.lower(): value for key, value in seen[0].header_items()}
        self.assertEqual(headers.get("x-requested-with"), "XMLHttpRequest")
        self.assertNotIn("origin", headers)


if __name__ == "__main__":
    unittest.main()

//! Publish the engine's echo-cancelled microphone to the desktop listener.
//!
//! When the engine owns the machine's audio it also owns the reference the
//! room hears, so the voice source is an ordinary patchbay source whose echo is
//! removed before publication. This module carries the cleaned PCM to a small
//! PipeWire/Pulse null sink: the supervisor's desktop tools can read its monitor
//! with the same `parec` they use for any other microphone, and nothing in the
//! engine links PulseAudio.
//!
//! The sink is not the default output and never carries the room's audio. It is
//! created when a patch with a `voice` source starts and unloaded when that
//! patch stops; a sink left by a crash is found by name on the next start and
//! reused so the listener's source comes back without a restart. The drain
//! thread reads only the patch's lock-free ring and a full ring drops rather
//! than stalling the device loop.

use std::io::Write;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::Duration;

use jawn_audio::{to_i16, Consumer, MonitorBus, Producer};

/// The null sink the cleaned voice is played into. Its monitor (`VOICE_SOURCE`)
/// is the source the desktop listener captures.
pub const VOICE_SINK: &str = "jawn_voice_aec";
pub const VOICE_SOURCE: &str = "jawn_voice_aec.monitor";

/// About 170 ms of stereo f32 at 48 kHz: the same cushion the live monitor uses.
const VOICE_RING_FRAMES: usize = 8192;

/// How many frames the drain thread converts at once. 512 is 10.7 ms at 48 kHz.
const VOICE_BLOCK_FRAMES: usize = 512;

/// How long the drain waits when the ring is empty or `pacat` is restarting.
const VOICE_TICK_MS: u64 = 5;

/// One published voice sink: the module id we own (if the sink was ours), the
/// drain thread and its stop flag.
pub struct VoiceOutput {
    stop: Arc<AtomicBool>,
    handle: Option<JoinHandle<()>>,
    module: Option<String>,
}

impl VoiceOutput {
    /// Create the voice sink and return the producer the patchbay pushes into.
    /// The caller attaches the producer to its [`crate::patchbay::Patchbay`];
    /// keeping this value alive keeps the sink and the `pacat` drain running.
    pub fn start(rate: u32) -> Result<(VoiceOutput, Producer), String> {
        if !jawn_audio::backends::command_exists("pactl") {
            return Err("no pactl on PATH; the voice source cannot be published".to_string());
        }
        if !jawn_audio::backends::command_exists("pacat") {
            return Err("no pacat on PATH; the voice source cannot be played".to_string());
        }
        let module = ensure_sink()?;
        let (producer, consumer) = MonitorBus::new(VOICE_RING_FRAMES);
        let stop = Arc::new(AtomicBool::new(false));
        let thread_stop = Arc::clone(&stop);
        let handle = thread::Builder::new()
            .name("jawn-audio-voice".to_string())
            .spawn(move || voice_worker(consumer, rate, thread_stop))
            .map_err(|error| {
                unload(module.clone());
                format!("cannot start the voice drain thread: {error}")
            })?;
        Ok((
            VoiceOutput {
                stop,
                handle: Some(handle),
                module,
            },
            producer,
        ))
    }

    /// Stop the drain and unload the sink this output created or adopted.
    pub fn finish(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
        if let Some(module) = self.module.take() {
            unload(Some(module));
        }
    }
}

impl Drop for VoiceOutput {
    fn drop(&mut self) {
        self.finish();
    }
}

/// Make sure the null sink exists, reusing one a crashed engine left behind.
/// Returns the module id to unload at stop, when the server tells us which
/// module owns the sink.
fn ensure_sink() -> Result<Option<String>, String> {
    let existing = pactl(&["list", "short", "sinks"])
        .map(|text| {
            text.lines().any(|line| {
                line.split_whitespace()
                    .nth(1)
                    .is_some_and(|name| name == VOICE_SINK)
            })
        })
        .unwrap_or(false);
    if existing {
        return Ok(module_for_sink());
    }
    let output = pactl(&["load-module", "module-null-sink", &format!("sink_name={VOICE_SINK}")])?;
    let id = output.trim();
    if id.is_empty() || !id.chars().all(|c| c.is_ascii_digit()) {
        return Err(format!("cannot create the {VOICE_SINK} sink: {}", output.trim()));
    }
    Ok(Some(id.to_string()))
}

/// The module whose `sink_name=` argument is our sink, if the server lists one.
fn module_for_sink() -> Option<String> {
    let listing = pactl(&["list", "short", "modules"]).ok()?;
    for line in listing.lines() {
        if line.contains(&format!("sink_name={VOICE_SINK}")) {
            if let Some(id) = line.split_whitespace().next() {
                if id.chars().all(|c| c.is_ascii_digit()) {
                    return Some(id.to_string());
                }
            }
        }
    }
    None
}

fn unload(module: Option<String>) {
    if let Some(id) = module {
        if !id.is_empty() {
            let _ = pactl(&["unload-module", &id]);
        }
    }
}

fn pactl(args: &[&str]) -> Result<String, String> {
    let output = Command::new("pactl")
        .args(args)
        .output()
        .map_err(|error| format!("pactl {}: {error}", args.join(" ")))?;
    if !output.status.success() {
        return Err(format!(
            "pactl {}: {}",
            args.join(" "),
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    Ok(String::from_utf8_lossy(&output.stdout).into_owned())
}

fn pacat_child(rate: u32) -> Result<Child, String> {
    Command::new("pacat")
        .args([
            "--playback",
            "--raw",
            &format!("--device={VOICE_SINK}"),
            "--format=s16le",
            &format!("--rate={rate}"),
            "--channels=1",
            "--latency-msec=20",
            "--client-name=jawn-voice-aec",
            "--stream-name=jawn-voice-aec",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|error| format!("cannot start pacat: {error}"))
}

fn voice_worker(consumer: Consumer, rate: u32, stop: Arc<AtomicBool>) {
    let mut child: Option<Child> = None;
    let mut block = vec![0.0f32; VOICE_BLOCK_FRAMES * 2];
    let mut bytes = vec![0u8; VOICE_BLOCK_FRAMES * 2];
    let mut complained = false;
    while !stop.load(Ordering::SeqCst) {
        if child.is_none() {
            match pacat_child(rate) {
                Ok(spawned) => {
                    child = Some(spawned);
                    complained = false;
                }
                Err(error) => {
                    if !complained {
                        complained = true;
                        eprintln!("jawn-audio: voice: {error}");
                    }
                    thread::sleep(Duration::from_millis(VOICE_TICK_MS));
                    continue;
                }
            }
        }
        let available = consumer.available();
        if available == 0 {
            thread::sleep(Duration::from_millis(VOICE_TICK_MS));
            continue;
        }
        let frames = available.min(VOICE_BLOCK_FRAMES);
        let got = consumer.pop(&mut block[..frames * 2]);
        if got == 0 {
            thread::sleep(Duration::from_millis(VOICE_TICK_MS));
            continue;
        }
        let mut at = 0;
        for frame in 0..got {
            let left = block[frame * 2];
            let right = block[frame * 2 + 1];
            let sample = to_i16((left + right) * 0.5);
            bytes[at..at + 2].copy_from_slice(&sample.to_le_bytes());
            at += 2;
        }
        let fed = child
            .as_mut()
            .and_then(|running| running.stdin.as_mut())
            .map(|stdin| stdin.write_all(&bytes[..at]).is_ok())
            .unwrap_or(false);
        if !fed {
            if let Some(mut done) = child.take() {
                let _ = done.kill();
                let _ = done.wait();
            }
        }
    }
    if let Some(mut done) = child.take() {
        let _ = done.kill();
        let _ = done.wait();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_published_names_are_the_ones_the_listener_reads() {
        assert_eq!(VOICE_SINK, "jawn_voice_aec");
        assert_eq!(VOICE_SOURCE, "jawn_voice_aec.monitor");
    }
}

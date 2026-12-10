//! A transport clip whose samples come from a running decoder instead of a
//! whole WAV held in memory.
//!
//! A Studio take is minutes, so [`crate::playback::TransportClip`] loads it once
//! and indexes it freely. A film is hours, and loading it would cost about a
//! gigabyte. This module supplies the other shape: the engine spawns one
//! `ffmpeg` per clip, reads its `s16le` stdout into a bounded
//! [`MonitorBus`](crate::monbus) ring, and the render thread pops one block per
//! period. Nothing is extracted to disk and no whole file is ever resident.
//!
//! # Why ffmpeg inside the engine
//!
//! The alternative is a manager-side `ffmpeg` writing PCM to a FIFO the engine
//! reads. That keeps the decoder out of the engine but adds a process and a
//! pipe the manager must keep in step with the transport (start, seek, pause).
//! Spawning here means the clip owns its decoder: it starts with the transport,
//! is killed when the clip is dropped (a stop, or a plan that replaces it), and
//! there is no FIFO whose stale bytes could survive a seek. The trade is a
//! runtime `ffmpeg` dependency on the engine path only: a machine without it
//! refuses the stream clip, and Music falls back to the extracted-WAV path.
//!
//! # One clip, one decoder, one channel
//!
//! The clip strip is mono, so stereo travels as two clips panned hard left and
//! right, exactly as the extracted path does. Each clip runs its own decoder
//! with a `pan` filter that duplicates the side it needs into both channels; the
//! ring is therefore always stereo and [`StreamSource::fill`] takes the left
//! sample. Two decoders per film is the price of keeping the existing mono strip
//! model; the film is read-only and the decode is far faster than real time.
//!
//! # Live, not placed
//!
//! A stream clip has no timeline position: the samples it plays are "now", in
//! order, and the transport's position stays the master clock. A seek replaces
//! the clip with a fresh decoder started at the requested second (the route
//! does this with a `transport` start or update), so there is no sample to
//! index and no discontinuity to repair here. An underrun is silence, never a
//! stall: the render thread must not block on a pipe.
//!
//! # Back-pressure
//!
//! `ffmpeg` decodes faster than the device consumes. Rather than let the ring
//! overflow (which drops the newest audio), the reader only reads while the
//! ring has room; the pipe and ffmpeg's own writes then throttle. A reader that
//! never gets room simply sleeps, and a stop wakes it by killing the child.
//!
//! # Dropping a clip is not the render thread's job
//!
//! [`StreamSource::finish`] kills the child, waits for it, and joins the
//! reader: correct, but a thread join with a process wait inside it. When the
//! transport replaces a clip mid-playback that drop used to land between two
//! device blocks on the render thread, where a wedged decoder could overrun a
//! 4 ms period. [`SourceReaper`] is the hand-off: the owner sends the source
//! over a channel and the reaper thread drops it, so the join happens there.
//!
//! The one ordering question is whether a replacement decoder may start while
//! the old one is still finishing. It may, and it already did: the socket
//! builds the replacement clip (which spawns its `ffmpeg` and waits for its
//! cushion) while the old clip is still playing on the render thread, so the
//! two decoders overlapped before this reaper existed. Nothing load-bearing
//! serialises them — `ffmpeg` opens the file read-only, writes no output
//! file, takes no port and has no lock to take, and its stdout pipe is its
//! own. The reaper only stretches that overlap by one kill/wait/join, which
//! is bounded by the `SIGKILL` it sends first. The reaper is FIFO and
//! single-threaded, so a burst of replacements finishes in the order they
//! were retired; each finish is a kill followed by a reap, never a wait on a
//! live decoder.

use std::io::{ErrorKind, Read};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{channel, Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use crate::monbus::{Consumer, MonitorBus, Producer};

/// Ring length in stereo frames: two seconds at 48 kHz. Large enough that a
/// scheduling hiccup is absorbed and a decoder start is not heard, small enough
/// that a seek's old cushion is not replayed.
pub const STREAM_RING_FRAMES: usize = 96_000;

/// Frames read per pipe read and pushed per ring write. One period is usually
/// 64–1024 frames, so this keeps the ring ahead without a burst.
pub const READ_CHUNK_FRAMES: usize = 1024;

/// How much audio a start waits for before the device opens: about 120 ms. The
/// first block is then sound rather than the decoder's startup gap.
const CUSHION_SECONDS: f64 = 0.12;

/// The longest a start waits for that cushion. A decoder that is merely slow
/// starts anyway (the first blocks are silent); one that never produces audio
/// is reported as a refusal so the caller can fall back.
const CUSHION_WAIT_MS: u64 = 1_500;

/// Which side of the source this clip carries.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StreamChannel {
    Left,
    Right,
    /// A downmix, for a mono source or a caller that does not want a side.
    Mono,
}

impl StreamChannel {
    /// The word the socket accepts in `"channel"`.
    pub fn parse(word: &str) -> Option<Self> {
        match word {
            "left" => Some(Self::Left),
            "right" => Some(Self::Right),
            "mono" => Some(Self::Mono),
            _ => None,
        }
    }

    /// The `pan` filter that puts this side in both output channels.
    fn pan(self) -> &'static str {
        match self {
            // `aformat` first makes a mono source stereo, so `c1` always exists.
            Self::Left => "pan=stereo|c0=c0|c1=c0",
            Self::Right => "pan=stereo|c0=c1|c1=c1",
            Self::Mono => "pan=stereo|c0=0.5*c0+0.5*c1|c1=0.5*c0+0.5*c1",
        }
    }
}

/// One ffmpeg-backed mono clip.
pub struct StreamSource {
    consumer: Consumer,
    /// Set when the owner drops the clip; the reader stops and stops counting
    /// an end as the file's own.
    stop: Arc<AtomicBool>,
    /// The decoder, so a drop can kill it and unblock the reader's pipe read.
    child: Arc<Mutex<Option<Child>>>,
    reader: Option<JoinHandle<()>>,
    /// Stereo scratch for one block's pop; sized by [`StreamSource::prepare`].
    scratch: Vec<f32>,
}

impl StreamSource {
    /// Spawn a decoder for `file`, beginning at `start` seconds, carrying
    /// `channel` at the device `rate`. The child is killed on drop.
    ///
    /// The call waits briefly for the first audio so a successful start means
    /// sound. A decoder that exits without producing any is a refusal, which is
    /// what lets the manager fall back to its extracted WAVs.
    pub fn new(file: &str, start: f64, channel: StreamChannel, rate: u32) -> Result<Self, String> {
        let start = if start.is_finite() && start >= 0.0 {
            start
        } else {
            0.0
        };
        let filter = format!("aformat=channel_layouts=stereo,{}", channel.pan());
        let mut child = Command::new("ffmpeg")
            .args([
                "-nostdin",
                "-hide_banner",
                "-loglevel",
                "error",
                "-ss",
                &format!("{start:.3}"),
                "-i",
                file,
                "-map",
                "0:a:0",
                "-vn",
                "-af",
                &filter,
                "-ac",
                "2",
                "-ar",
                &rate.to_string(),
                "-f",
                "s16le",
                "pipe:1",
            ])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|error| format!("cannot start ffmpeg for {file}: {error}"))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| format!("ffmpeg for {file} has no output pipe"))?;

        let (producer, consumer) = MonitorBus::new(STREAM_RING_FRAMES);
        let stop = Arc::new(AtomicBool::new(false));
        let eof = Arc::new(AtomicBool::new(false));
        let child_slot = Arc::new(Mutex::new(Some(child)));
        let spawned = {
            let stop = Arc::clone(&stop);
            let eof = Arc::clone(&eof);
            let child_slot = Arc::clone(&child_slot);
            thread::Builder::new()
                .name("jawn-audio-stream".to_string())
                .spawn(move || {
                    let ended = read_pcm(stdout, &producer, &stop);
                    // A stop is the owner's doing, not the file reaching its
                    // end; only the latter is a true EOF for the caller.
                    if ended && !stop.load(Ordering::SeqCst) {
                        eof.store(true, Ordering::SeqCst);
                    }
                    if let Some(mut child) = child_slot
                        .lock()
                        .unwrap_or_else(|poison| poison.into_inner())
                        .take()
                    {
                        let _ = child.wait();
                    }
                })
        };
        let reader = match spawned {
            Ok(handle) => handle,
            Err(error) => {
                if let Some(mut child) = child_slot
                    .lock()
                    .unwrap_or_else(|poison| poison.into_inner())
                    .take()
                {
                    let _ = child.kill();
                    let _ = child.wait();
                }
                return Err(format!(
                    "cannot start the stream reader for {file}: {error}"
                ));
            }
        };

        let mut source = StreamSource {
            consumer,
            stop,
            child: child_slot,
            reader: Some(reader),
            scratch: Vec::new(),
        };
        let cushion = (f64::from(rate) * CUSHION_SECONDS) as usize;
        let deadline = Instant::now() + Duration::from_millis(CUSHION_WAIT_MS);
        while source.consumer.available() < cushion
            && !eof.load(Ordering::SeqCst)
            && Instant::now() < deadline
        {
            thread::sleep(Duration::from_millis(2));
        }
        if eof.load(Ordering::SeqCst) && source.consumer.available() == 0 {
            source.finish();
            return Err(format!(
                "{file}: ffmpeg produced no audio at {start:.3}s (no audio stream, or the file cannot be decoded)"
            ));
        }
        Ok(source)
    }

    /// Size the pop scratch for a prepared block. Called once at prepare, never
    /// on the audio path.
    pub fn prepare(&mut self, frames: usize) {
        if self.scratch.len() < frames * 2 {
            self.scratch.resize(frames * 2, 0.0);
        }
    }

    /// Fill `out` with the next block, taking the left (duplicated) channel of
    /// the stereo ring. An underrun is silence, already zero-filled by the pop.
    pub fn fill(&mut self, out: &mut [f32]) {
        let frames = out.len();
        if self.scratch.len() < frames * 2 {
            // Only reachable if a caller skipped `prepare`; the audio thread
            // still must not index past the buffer.
            self.scratch.resize(frames * 2, 0.0);
        }
        let stereo = &mut self.scratch[..frames * 2];
        self.consumer.pop(stereo);
        for (frame, sample) in out.iter_mut().enumerate() {
            *sample = stereo[frame * 2];
        }
    }

    /// Stop the decoder and join the reader. Idempotent.
    pub fn finish(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(mut child) = self
            .child
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
            .take()
        {
            let _ = child.kill();
            let _ = child.wait();
        }
        if let Some(reader) = self.reader.take() {
            let _ = reader.join();
        }
    }
}

impl Drop for StreamSource {
    fn drop(&mut self) {
        self.finish();
    }
}

/// A one-thread queue that drops what it is handed, off the handing thread.
///
/// [`SourceReaper::retire`] only sends: it never runs the item's `Drop`, so a
/// drop that kills a process, waits for it and joins a reader (a
/// [`StreamSource`]) costs the caller a channel send. The thread is spawned
/// lazily on the first retire, so an owner that never retires anything runs no
/// extra thread. Items drop in FIFO order on that thread.
///
/// Dropping the reaper closes the channel and joins the thread, so every
/// queued item has finished dropping by the time the drop returns. That join
/// is process teardown (a transport stopping), where blocking is acceptable;
/// it must never be reached from a steady-state block.
pub struct SourceReaper<T> {
    tx: Option<Sender<T>>,
    /// Held only until the lazy spawn; `None` once the thread owns it.
    rx: Option<Receiver<T>>,
    handle: Option<JoinHandle<()>>,
}

impl<T> SourceReaper<T> {
    pub fn new() -> Self {
        let (tx, rx) = channel();
        SourceReaper {
            tx: Some(tx),
            rx: Some(rx),
            handle: None,
        }
    }

    /// Hand `item` to the reaper thread and return at once. `true` means the
    /// reaper now owns it. `false` means the item was dropped here instead —
    /// the thread could not spawn, or the channel is already closed — which
    /// keeps the item's teardown correct at the price of doing it on this
    /// thread; that path is a failed spawn, not a routine one.
    pub fn retire(&mut self, mut item: T) -> bool
    where
        T: Send + 'static,
    {
        if self.handle.is_none() {
            let Some(rx) = self.rx.take() else {
                drop(item);
                return false;
            };
            match thread::Builder::new()
                .name("jawn-audio-reaper".to_string())
                .spawn(move || {
                    while let Ok(queued) = rx.recv() {
                        drop(queued);
                    }
                }) {
                Ok(handle) => self.handle = Some(handle),
                Err(_) => {
                    drop(item);
                    return false;
                }
            }
        }
        let tx = match self.tx.as_ref() {
            Some(tx) => tx,
            None => {
                drop(item);
                return false;
            }
        };
        match tx.send(item) {
            Ok(()) => true,
            Err(error) => {
                // The receiver is gone (the thread ended); the send hands the
                // item back, so drop it here rather than lose it silently.
                item = error.0;
                drop(item);
                false
            }
        }
    }
}

impl<T> Default for SourceReaper<T> {
    fn default() -> Self {
        Self::new()
    }
}

impl<T> Drop for SourceReaper<T> {
    fn drop(&mut self) {
        // Closing the sender is the thread's exit signal: it drains what is
        // queued, sees the channel close, and returns for the join.
        self.tx.take();
        self.rx.take();
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

/// Read `s16le` stereo from `reader` into `producer` until EOF or `stop`.
///
/// Returns `true` on the pipe's own end, `false` when `stop` asked it to finish.
/// Never blocks past a stop: the owner kills the child, which closes the pipe.
fn read_pcm(mut reader: impl Read, producer: &Producer, stop: &AtomicBool) -> bool {
    // Room for the carry (fewer than four bytes) plus one whole chunk.
    let mut bytes = vec![0u8; READ_CHUNK_FRAMES * 4 + 4];
    let mut carry = 0usize;
    let mut samples: Vec<f32> = Vec::with_capacity(READ_CHUNK_FRAMES * 2);
    loop {
        if stop.load(Ordering::SeqCst) {
            return false;
        }
        // Back-pressure: wait for room rather than overflow (which drops the
        // newest frames). The pipe then holds the decoder's excess.
        if producer.free() < READ_CHUNK_FRAMES {
            thread::sleep(Duration::from_millis(4));
            continue;
        }
        let got = match reader.read(&mut bytes[carry..carry + READ_CHUNK_FRAMES * 4]) {
            Ok(0) => return true,
            Ok(count) => count,
            Err(error) if error.kind() == ErrorKind::Interrupted => continue,
            Err(_) => return true,
        };
        let total = carry + got;
        let whole = total / 4 * 4;
        samples.clear();
        let mut at = 0;
        while at < whole {
            let left = i16::from_le_bytes([bytes[at], bytes[at + 1]]);
            let right = i16::from_le_bytes([bytes[at + 2], bytes[at + 3]]);
            samples.push(f32::from(left) / 32_768.0);
            samples.push(f32::from(right) / 32_768.0);
            at += 4;
        }
        if whole > 0 {
            producer.push(&samples);
        }
        carry = total - whole;
        if carry > 0 {
            bytes.copy_within(whole..total, 0);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    fn s16(value: i16) -> [u8; 2] {
        value.to_le_bytes()
    }

    #[test]
    fn a_channel_word_parses_and_refuses_anything_else() {
        assert_eq!(StreamChannel::parse("left"), Some(StreamChannel::Left));
        assert_eq!(StreamChannel::parse("right"), Some(StreamChannel::Right));
        assert_eq!(StreamChannel::parse("mono"), Some(StreamChannel::Mono));
        assert_eq!(StreamChannel::parse("centre"), None);
    }

    #[test]
    fn the_left_filter_duplicates_the_left_channel() {
        assert_eq!(
            StreamChannel::Left.pan(),
            "pan=stereo|c0=c0|c1=c0",
            "a mono source becomes stereo first via aformat"
        );
    }

    #[test]
    fn read_pcm_converts_interleaved_s16_to_stereo_f32() {
        let mut payload = Vec::new();
        for (left, right) in [(16_384i16, -16_384i16), (0, 8_192)] {
            payload.extend_from_slice(&s16(left));
            payload.extend_from_slice(&s16(right));
        }
        let (producer, consumer) = MonitorBus::new(STREAM_RING_FRAMES);
        let stop = AtomicBool::new(false);
        let ended = read_pcm(Cursor::new(payload), &producer, &stop);
        assert!(ended, "a Cursor reaches EOF");

        let mut out = vec![0.0f32; 8];
        assert_eq!(consumer.pop(&mut out), 2);
        assert!((out[0] - 0.5).abs() < 1e-6);
        assert!((out[1] + 0.5).abs() < 1e-6);
        assert!((out[2] - 0.0).abs() < 1e-6);
        assert!((out[3] - 0.25).abs() < 1e-6);
    }

    #[test]
    fn read_pcm_reassembles_a_frame_split_across_reads() {
        // A reader that returns one byte at a time is the worst pipe split.
        struct Trickle(Vec<u8>, usize);
        impl Read for Trickle {
            fn read(&mut self, out: &mut [u8]) -> std::io::Result<usize> {
                if self.1 >= self.0.len() {
                    return Ok(0);
                }
                out[0] = self.0[self.1];
                self.1 += 1;
                Ok(1)
            }
        }
        let payload = [0x00u8, 0x10, 0x00, 0xF0]; // +4096, -4096
        let (producer, consumer) = MonitorBus::new(STREAM_RING_FRAMES);
        let stop = AtomicBool::new(false);
        assert!(read_pcm(Trickle(payload.to_vec(), 0), &producer, &stop));
        let mut out = vec![0.0f32; 2];
        assert_eq!(consumer.pop(&mut out), 1);
        assert!((out[0] - 0.125).abs() < 1e-6);
        assert!((out[1] + 0.125).abs() < 1e-6);
    }

    #[test]
    fn a_retired_item_drops_on_the_reaper_thread_without_blocking_the_caller() {
        use std::sync::atomic::AtomicUsize;
        use std::sync::mpsc::{channel, Receiver, Sender};

        // A stand-in for a StreamSource whose finish wedges: its Drop reports
        // the thread it runs on, signals that it started, then blocks until
        // the test releases it. Retiring it must return anyway — the retire
        // below only completes (program order) before the release is sent,
        // which is what keeps a wedged finish off the evidence thread.
        struct Wedged {
            entered: Sender<()>,
            release: Receiver<()>,
            dropped_on: Arc<Mutex<Option<thread::ThreadId>>>,
            finished: Arc<AtomicUsize>,
        }
        impl Drop for Wedged {
            fn drop(&mut self) {
                *self
                    .dropped_on
                    .lock()
                    .unwrap_or_else(|poison| poison.into_inner()) =
                    Some(thread::current().id());
                let _ = self.entered.send(());
                let _ = self.release.recv();
                self.finished.fetch_add(1, Ordering::SeqCst);
            }
        }

        let (entered_tx, entered_rx) = channel();
        let (release_tx, release_rx) = channel();
        let dropped_on = Arc::new(Mutex::new(None));
        let finished = Arc::new(AtomicUsize::new(0));
        let caller = thread::current().id();
        let mut reaper = SourceReaper::new();
        assert!(
            reaper.retire(Wedged {
                entered: entered_tx,
                release: release_rx,
                dropped_on: Arc::clone(&dropped_on),
                finished: Arc::clone(&finished),
            }),
            "the reaper took the item"
        );
        entered_rx
            .recv_timeout(Duration::from_secs(5))
            .expect("the reaper started the wedged drop");
        let on = *dropped_on
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        let on = on.expect("the wedged drop recorded its thread");
        assert_ne!(on, caller, "the drop ran on the retiring thread");
        assert_eq!(
            finished.load(Ordering::SeqCst),
            0,
            "the wedged drop finished before its release"
        );

        release_tx.send(()).expect("release the wedged drop");
        drop(reaper);
        assert_eq!(
            finished.load(Ordering::SeqCst),
            1,
            "dropping the reaper returned before the queued drop finished"
        );
    }

    #[test]
    fn a_reaper_that_never_retires_spawns_no_thread_and_drops_cleanly() {
        let reaper: SourceReaper<StreamSource> = SourceReaper::new();
        drop(reaper);
    }

    #[test]
    fn a_stopped_reader_reports_not_an_end() {
        // A reader that never produces anything, with stop already set: the
        // loop exits at the top and says the stop, not the file, ended it.
        struct Never;
        impl Read for Never {
            fn read(&mut self, _out: &mut [u8]) -> std::io::Result<usize> {
                Ok(0)
            }
        }
        let (producer, _consumer) = MonitorBus::new(STREAM_RING_FRAMES);
        let stop = AtomicBool::new(true);
        assert!(!read_pcm(Never, &producer, &stop));
    }
}

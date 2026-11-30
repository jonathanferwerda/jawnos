//! The picture pacing state machine.
//!
//! Everything here is pure: methods take the current `Instant`, so the rules
//! from protocol §3 and §6 can be unit-tested without a screen, a socket or a
//! clock. The wiring feeds captured frames in and asks for a decision; a
//! decision either sends one §3 frame (with its sequence number and any
//! geometry change) or explains the skip.
//!
//! Rules implemented:
//!
//! - `welcome.fps` is a ceiling; the rate halves after 2 s without an ack,
//!   never below 1 fps, and a later ack restores the ceiling.
//! - At most two frames may be unacknowledged.
//! - JPEG quality is clamped to 1..=95.
//! - No two frames are sent closer together than `1 / fps`.
//! - An unchanged raw frame is skipped.
//! - A change in capture size emits `geometry` before the following frame.
//! - Counters for the 5 s `stats` message: fps, kbps, capture_ms, encode_ms,
//!   queue and the last seq.

use std::collections::VecDeque;
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use crate::capture::CapturedFrame;

/// §3: never queue more than two unacknowledged frames.
pub const MAX_IN_FLIGHT: usize = 2;
/// §3/§6: no ack for this long halves the rate.
pub const ACK_TIMEOUT: Duration = Duration::from_secs(2);
/// §6: `stats` every five seconds.
pub const STATS_INTERVAL: Duration = Duration::from_secs(5);
/// The rate never falls below this while waiting for an ack.
pub const MIN_FPS: u32 = 1;
/// A viewer cannot raise the ceiling past this.
pub const MAX_FPS: u32 = 60;
/// §2: quality is a JPEG quality in 1..=95.
pub const MIN_QUALITY: u8 = 1;
pub const MAX_QUALITY: u8 = 95;
/// Used when the viewer's welcome did not name a rate.
pub const DEFAULT_FPS: u32 = 15;

/// A size change the viewer must hear about before the frame it applies to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Geometry {
    pub width: u32,
    pub height: u32,
}

/// Why a frame was not sent.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SkipReason {
    /// The viewer asked for no pictures.
    Paused,
    /// Two frames are already waiting for an ack.
    InFlight,
    /// The minimum interval since the last send has not elapsed.
    TooSoon,
    /// The raw pixels are identical to the last frame sent.
    Unchanged,
}

/// What to do with one captured frame.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Decision {
    Send {
        seq: u32,
        /// `Some` when the geometry message must precede this frame.
        geometry: Option<Geometry>,
    },
    Skip(SkipReason),
}

/// One `stats` payload (§6).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Stats {
    pub fps: f64,
    pub kbps: f64,
    pub capture_ms: f64,
    pub encode_ms: f64,
    pub queue: usize,
    pub seq: u32,
}

impl Stats {
    /// The §6 `stats` message for either transport.
    pub fn to_json(&self) -> Value {
        json!({
            "type": "stats",
            "fps": self.fps,
            "kbps": self.kbps,
            "capture_ms": self.capture_ms,
            "encode_ms": self.encode_ms,
            "queue": self.queue,
            "seq": self.seq,
        })
    }
}

/// The pacing state for one session.
pub struct Pacer {
    base_fps: u32,
    fps: u32,
    quality: u8,
    paused: bool,
    last_ack_at: Instant,
    in_flight: VecDeque<u32>,
    next_seq: u32,
    last_seq: u32,
    last_send_at: Option<Instant>,
    last_hash: Option<u64>,
    last_geometry: Option<Geometry>,
    last_captured_at: Option<Instant>,
    window_start: Instant,
    window_frames: u64,
    window_bytes: u64,
    window_capture_ms: f64,
    window_capture_count: u64,
    window_encode_ms: f64,
}

impl Pacer {
    /// `fps` is the viewer's ceiling (`0` means unspecified), `quality` its
    /// JPEG quality (`0` means unspecified). Both are clamped.
    pub fn new(fps: u32, quality: u32, now: Instant) -> Self {
        let fps = if fps == 0 { DEFAULT_FPS } else { fps }.clamp(MIN_FPS, MAX_FPS);
        let quality = if quality == 0 {
            crate::capture::DEFAULT_QUALITY
        } else {
            quality
        }
        .clamp(u32::from(MIN_QUALITY), u32::from(MAX_QUALITY)) as u8;
        Self {
            base_fps: fps,
            fps,
            quality,
            paused: false,
            last_ack_at: now,
            in_flight: VecDeque::with_capacity(MAX_IN_FLIGHT),
            next_seq: 1,
            last_seq: 0,
            last_send_at: None,
            last_hash: None,
            last_geometry: None,
            last_captured_at: None,
            window_start: now,
            window_frames: 0,
            window_bytes: 0,
            window_capture_ms: 0.0,
            window_capture_count: 0,
            window_encode_ms: 0.0,
        }
    }

    pub fn fps(&self) -> u32 {
        self.fps
    }

    pub fn base_fps(&self) -> u32 {
        self.base_fps
    }

    pub fn quality(&self) -> u8 {
        self.quality
    }

    pub fn paused(&self) -> bool {
        self.paused
    }

    pub fn in_flight(&self) -> usize {
        self.in_flight.len()
    }

    pub fn last_seq(&self) -> u32 {
        self.last_seq
    }

    /// The minimum gap between two sends at the current rate.
    pub fn min_interval(&self) -> Duration {
        Duration::from_secs_f64(1.0 / f64::from(self.fps))
    }

    /// Advance the ack watchdog. Call it before [`next_frame`](Self::next_frame)
    /// or on a timer while no frames arrive.
    pub fn tick(&mut self, now: Instant) {
        if self.paused {
            return;
        }
        if now.saturating_duration_since(self.last_ack_at) >= ACK_TIMEOUT {
            self.fps = (self.fps / 2).max(MIN_FPS);
            // Start another window, so a sustained silence halves again.
            self.last_ack_at = now;
        }
    }

    /// A viewer ack frees every frame up to `seq` and restores the ceiling.
    pub fn ack(&mut self, seq: u32, now: Instant) {
        while let Some(front) = self.in_flight.front().copied() {
            if front <= seq {
                self.in_flight.pop_front();
            } else {
                break;
            }
        }
        self.last_ack_at = now;
        self.fps = self.base_fps;
    }

    /// Stop sending; the capture thread stops encoding too.
    pub fn pause(&mut self) {
        self.paused = true;
    }

    /// Resume sending. Outstanding frames are abandoned and the next frame
    /// goes as soon as the pacer allows it.
    pub fn resume(&mut self, now: Instant) {
        self.paused = false;
        self.in_flight.clear();
        self.last_send_at = None;
        self.last_ack_at = now;
        self.fps = self.base_fps;
    }

    /// Record the capture cadence for `stats`, including frames the pacer will
    /// skip: `capture_ms` describes the capture pipeline, not the send rate.
    fn record_capture(&mut self, at: Instant) {
        if let Some(previous) = self.last_captured_at {
            self.window_capture_ms += at.saturating_duration_since(previous).as_secs_f64() * 1000.0;
            self.window_capture_count += 1;
        }
        self.last_captured_at = Some(at);
    }

    /// Decide whether this captured frame becomes a picture.
    pub fn next_frame(&mut self, frame: &CapturedFrame, now: Instant) -> Decision {
        if self.paused {
            return Decision::Skip(SkipReason::Paused);
        }
        self.tick(now);
        self.record_capture(frame.captured_at);

        if self.in_flight.len() >= MAX_IN_FLIGHT {
            return Decision::Skip(SkipReason::InFlight);
        }
        if let Some(last) = self.last_send_at {
            if now.saturating_duration_since(last) < self.min_interval() {
                return Decision::Skip(SkipReason::TooSoon);
            }
        }

        let geometry = Geometry {
            width: frame.width,
            height: frame.height,
        };
        let geometry_changed = self.last_geometry != Some(geometry);
        if !geometry_changed && self.last_hash == Some(frame.hash) {
            return Decision::Skip(SkipReason::Unchanged);
        }

        let seq = self.next_seq;
        self.next_seq = if self.next_seq == u32::MAX {
            1
        } else {
            self.next_seq + 1
        };
        self.last_seq = seq;
        self.last_send_at = Some(now);
        self.last_hash = Some(frame.hash);
        self.in_flight.push_back(seq);
        if geometry_changed {
            self.last_geometry = Some(geometry);
        }

        self.window_encode_ms += frame.encode_ms;
        self.window_frames += 1;
        self.window_bytes += frame.jpeg.len() as u64;

        Decision::Send {
            seq,
            geometry: geometry_changed.then_some(geometry),
        }
    }

    /// §6 stats over the window since the previous call, then start a new one.
    /// `queue` is the frames still waiting in the capture channel.
    pub fn take_stats(&mut self, now: Instant, queue: usize) -> Stats {
        let seconds = now
            .saturating_duration_since(self.window_start)
            .as_secs_f64();
        let fps = if seconds > 0.0 {
            self.window_frames as f64 / seconds
        } else {
            0.0
        };
        let kbps = if seconds > 0.0 {
            self.window_bytes as f64 * 8.0 / seconds / 1000.0
        } else {
            0.0
        };
        let capture_ms = if self.window_capture_count > 0 {
            self.window_capture_ms / self.window_capture_count as f64
        } else {
            0.0
        };
        let encode_ms = if self.window_frames > 0 {
            self.window_encode_ms / self.window_frames as f64
        } else {
            0.0
        };
        let stats = Stats {
            fps,
            kbps,
            capture_ms,
            encode_ms,
            queue,
            seq: self.last_seq,
        };
        self.window_start = now;
        self.window_frames = 0;
        self.window_bytes = 0;
        self.window_capture_ms = 0.0;
        self.window_capture_count = 0;
        self.window_encode_ms = 0.0;
        stats
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn frame(width: u32, height: u32, hash: u64, at: Instant, encode_ms: f64) -> CapturedFrame {
        CapturedFrame {
            width,
            height,
            jpeg: vec![0xFF, 0xD8, 0xFF, hash as u8, 0, 0, 0, 0],
            captured_at: at,
            encode_ms,
            hash,
        }
    }

    fn ms(value: u64) -> Duration {
        Duration::from_millis(value)
    }

    #[test]
    fn the_first_frame_is_sent_with_geometry_and_seq_one() {
        let now = Instant::now();
        let mut pacer = Pacer::new(15, 75, now);
        let decision = pacer.next_frame(&frame(1280, 800, 1, now, 2.0), now);
        assert_eq!(
            decision,
            Decision::Send {
                seq: 1,
                geometry: Some(Geometry {
                    width: 1280,
                    height: 800
                }),
            }
        );
        assert_eq!(pacer.in_flight(), 1);
        assert_eq!(pacer.last_seq(), 1);
    }

    #[test]
    fn two_unacknowledged_frames_block_the_third() {
        let now = Instant::now();
        let mut pacer = Pacer::new(15, 75, now);
        assert!(matches!(
            pacer.next_frame(&frame(10, 10, 1, now, 1.0), now),
            Decision::Send {
                seq: 1,
                geometry: Some(_)
            }
        ));
        let second = now + ms(100);
        assert!(matches!(
            pacer.next_frame(&frame(10, 10, 2, second, 1.0), second),
            Decision::Send {
                seq: 2,
                geometry: None
            }
        ));
        let third = now + ms(200);
        assert_eq!(
            pacer.next_frame(&frame(10, 10, 3, third, 1.0), third),
            Decision::Skip(SkipReason::InFlight)
        );
        assert_eq!(pacer.in_flight(), 2);
    }

    #[test]
    fn an_ack_frees_the_in_flight_window() {
        let now = Instant::now();
        let mut pacer = Pacer::new(15, 75, now);
        pacer.next_frame(&frame(10, 10, 1, now, 1.0), now);
        let second = now + ms(100);
        pacer.next_frame(&frame(10, 10, 2, second, 1.0), second);
        assert_eq!(pacer.in_flight(), 2);
        pacer.ack(2, second);
        assert_eq!(pacer.in_flight(), 0);
        let third = now + ms(200);
        assert!(matches!(
            pacer.next_frame(&frame(10, 10, 3, third, 1.0), third),
            Decision::Send { seq: 3, .. }
        ));
    }

    #[test]
    fn two_seconds_without_an_ack_halves_the_rate_until_one_fps() {
        let now = Instant::now();
        let mut pacer = Pacer::new(15, 75, now);
        pacer.next_frame(&frame(10, 10, 1, now, 1.0), now);
        pacer.tick(now + ACK_TIMEOUT);
        assert_eq!(pacer.fps(), 7);
        pacer.tick(now + ACK_TIMEOUT * 2);
        assert_eq!(pacer.fps(), 3);
        pacer.tick(now + ACK_TIMEOUT * 3);
        assert_eq!(pacer.fps(), 1);
        pacer.tick(now + ACK_TIMEOUT * 20);
        assert_eq!(pacer.fps(), 1, "the rate never falls below one fps");
    }

    #[test]
    fn an_ack_restores_the_ceiling() {
        let now = Instant::now();
        let mut pacer = Pacer::new(15, 75, now);
        pacer.next_frame(&frame(10, 10, 1, now, 1.0), now);
        pacer.tick(now + ACK_TIMEOUT);
        assert_eq!(pacer.fps(), 7);
        let acked = now + ACK_TIMEOUT + ms(50);
        pacer.ack(1, acked);
        assert_eq!(pacer.fps(), 15);
        assert_eq!(pacer.in_flight(), 0);
    }

    #[test]
    fn the_fps_and_quality_are_clamped() {
        let now = Instant::now();
        assert_eq!(Pacer::new(0, 200, now).fps(), DEFAULT_FPS);
        assert_eq!(Pacer::new(1_000, 200, now).fps(), MAX_FPS);
        assert_eq!(Pacer::new(15, 200, now).quality(), MAX_QUALITY);
        assert_eq!(Pacer::new(15, 0, now).quality(), 75);
    }

    #[test]
    fn pause_stops_pictures_immediately_and_resume_restarts() {
        let now = Instant::now();
        let mut pacer = Pacer::new(15, 75, now);
        pacer.pause();
        assert_eq!(
            pacer.next_frame(&frame(10, 10, 1, now, 1.0), now),
            Decision::Skip(SkipReason::Paused),
            "a queued frame is not sent after pause"
        );
        pacer.resume(now);
        assert!(matches!(
            pacer.next_frame(&frame(10, 10, 1, now, 1.0), now),
            Decision::Send { seq: 1, .. }
        ));
    }

    #[test]
    fn the_minimum_interval_holds_frames_back() {
        let now = Instant::now();
        let mut pacer = Pacer::new(15, 75, now);
        assert!(matches!(
            pacer.next_frame(&frame(10, 10, 1, now, 1.0), now),
            Decision::Send { .. }
        ));
        let too_soon = now + ms(10);
        assert_eq!(
            pacer.next_frame(&frame(10, 10, 2, too_soon, 1.0), too_soon),
            Decision::Skip(SkipReason::TooSoon)
        );
        let late_enough = now + ms(70);
        assert!(matches!(
            pacer.next_frame(&frame(10, 10, 2, late_enough, 1.0), late_enough),
            Decision::Send { .. }
        ));
    }

    #[test]
    fn an_unchanged_frame_is_skipped_but_a_small_change_is_not() {
        let now = Instant::now();
        let mut pacer = Pacer::new(15, 75, now);
        pacer.next_frame(&frame(10, 10, 7, now, 1.0), now);
        let later = now + ms(100);
        assert_eq!(
            pacer.next_frame(&frame(10, 10, 7, later, 1.0), later),
            Decision::Skip(SkipReason::Unchanged)
        );
        let changed = now + ms(200);
        assert!(matches!(
            pacer.next_frame(&frame(10, 10, 8, changed, 1.0), changed),
            Decision::Send { .. }
        ));
    }

    #[test]
    fn a_geometry_change_is_announced_before_the_frame() {
        let now = Instant::now();
        let mut pacer = Pacer::new(15, 75, now);
        assert!(matches!(
            pacer.next_frame(&frame(10, 10, 1, now, 1.0), now),
            Decision::Send {
                seq: 1,
                geometry: Some(_)
            }
        ));
        let second = now + ms(100);
        assert!(matches!(
            pacer.next_frame(&frame(10, 10, 2, second, 1.0), second),
            Decision::Send {
                seq: 2,
                geometry: None
            }
        ));
        pacer.ack(2, second);
        let resized = now + ms(200);
        assert_eq!(
            pacer.next_frame(&frame(20, 10, 3, resized, 1.0), resized),
            Decision::Send {
                seq: 3,
                geometry: Some(Geometry {
                    width: 20,
                    height: 10
                }),
            }
        );
        // Same new size, same pixels: nothing to send.
        let same = now + ms(300);
        assert_eq!(
            pacer.next_frame(&frame(20, 10, 3, same, 1.0), same),
            Decision::Skip(SkipReason::Unchanged)
        );
    }

    #[test]
    fn stats_count_frames_bytes_and_timings() {
        let now = Instant::now();
        let mut pacer = Pacer::new(15, 75, now);
        pacer.next_frame(&frame(10, 10, 1, now, 2.0), now);
        let second = now + ms(100);
        pacer.next_frame(&frame(10, 10, 2, second, 4.0), second);
        let stats = pacer.take_stats(now + ms(1_000), 3);
        assert!((stats.fps - 2.0).abs() < 1e-9, "fps: {}", stats.fps);
        let expected_kbps = (8 * 8 * 2) as f64 / 1.0 / 1000.0;
        assert!(
            (stats.kbps - expected_kbps).abs() < 1e-9,
            "kbps: {} vs {expected_kbps}",
            stats.kbps
        );
        assert!(
            (stats.capture_ms - 100.0).abs() < 1e-9,
            "capture_ms: {}",
            stats.capture_ms
        );
        assert!(
            (stats.encode_ms - 3.0).abs() < 1e-9,
            "encode_ms: {}",
            stats.encode_ms
        );
        assert_eq!(stats.queue, 3);
        assert_eq!(stats.seq, 2);
    }

    #[test]
    fn stats_start_a_new_window() {
        let now = Instant::now();
        let mut pacer = Pacer::new(15, 75, now);
        pacer.next_frame(&frame(10, 10, 1, now, 1.0), now);
        let first = pacer.take_stats(now + ms(1_000), 0);
        assert!((first.fps - 1.0).abs() < 1e-9);
        let quiet = pacer.take_stats(now + ms(2_000), 0);
        assert_eq!(quiet.fps, 0.0, "no frames in the new window");
        assert_eq!(quiet.seq, 1, "the last seq is still reported");
    }

    #[test]
    fn sequence_numbers_skip_zero_on_wrap() {
        let now = Instant::now();
        let mut pacer = Pacer::new(1_000, 75, now);
        pacer.next_seq = u32::MAX;
        let decision = pacer.next_frame(&frame(10, 10, 1, now, 1.0), now);
        assert!(matches!(decision, Decision::Send { seq: u32::MAX, .. }));
        let next = now + ms(20);
        let decision = pacer.next_frame(&frame(10, 10, 2, next, 1.0), next);
        assert!(
            matches!(decision, Decision::Send { seq: 1, .. }),
            "seq restarts at 1, never 0: {decision:?}"
        );
    }
}

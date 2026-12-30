//! P6 zone sinks: the declared-latency placement a room bus is sent with.
//!
//! A zone is a declared-latency node, not a promise (`docs/studio-audio-roadmap.md`
//! D10 and P6): an amp node (class F, ESP32 + I2S) or the watch (class E) is
//! discovered over mDNS and fed by a bus. It runs no clock handshake and owns
//! no session — the engine places the bus by the latency the node advertises
//! and sends it as PCM16 datagrams on the `jawn-audio` header (`proto.rs`),
//! one stream per zone sink.
//!
//! # The placement
//!
//! [`ZonePlacement`] is the stable buffer the plan describes: a circular delay
//! of `buffer_frames` stereo frames (`latency_ms * rate / 1000`, e.g. 50 ms at
//! 48 kHz = 2400 frames). The bus enters at the head and leaves
//! `buffer_frames` frames later; the first `buffer_frames` frames out are
//! silence while the delay fills. The delay is fixed once the plan compiles,
//! so a long run never drifts and the node's buffer never runs dry or grows: a
//! block is always exactly the declared latency behind the mix.
//!
//! # The sender
//!
//! [`ZoneSender`] owns the UDP socket and one thread. The audio thread pushes
//! placed blocks into a lock-free monitor-bus ring (`monbus`), which never
//! blocks and never allocates; the thread drains whole blocks into
//! `ZONE_DATAGRAM_FRAMES`-frame PCM16 datagrams and sends them to the node's
//! address. A node that has gone away is counted, never fatal: the patch keeps
//! running and the next datagram simply tries again.
//!
//! # Streams
//!
//! The 16-bit `stream` field is `ZONE_STREAM_BASE` + the sink's index in the
//! compiled plan, in the top half of the field the peer uplink never uses (its
//! audio streams are `0x1000..=0x7FFF`, `bearing.rs`). `session` is zero: a
//! zone is not a clock session. `master_sample` is the running frame count of
//! the zone feed, so a node that knows where it should be can place or drop a
//! datagram by its own clock rather than by arrival time.

use std::net::{SocketAddr, UdpSocket};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::Duration;

use crate::monbus::Consumer;
use crate::{encode_datagram, to_i16, Codec, Header, HEADER_LEN};

/// The first stream id a zone sink feed uses. The peer uplink's audio streams
/// occupy `0x1000..=0x7FFF` (`bearing.rs`), so the top half is the zones'.
pub const ZONE_STREAM_BASE: u16 = 0x8000;

/// The last stream id a zone sink feed may use (0xFFFF stays unassigned).
pub const ZONE_STREAM_LAST: u16 = 0xFFFE;

/// Whole stereo frames per zone datagram: 256 frames is 5.33 ms at 48 kHz,
/// about one device period, and keeps a 1024-byte PCM16 payload small enough
/// to never fragment on the house LAN.
pub const ZONE_DATAGRAM_FRAMES: usize = 256;

/// The sanity bound a zone's declared latency shares with a peer's, in
/// milliseconds. The P6 amp range is 30-80 ms; a declaration outside this is a
/// typo or a different unit, not a buffer.
pub const ZONE_MAX_LATENCY_MS: f64 = 2_000.0;

/// The declared-latency range a zone node advertises in P6 (ms).
pub const ZONE_LATENCY_MIN_MS: f64 = 30.0;
pub const ZONE_LATENCY_MAX_MS: f64 = 80.0;

/// Whether `id` is a zone feed stream.
pub fn is_zone_stream(id: u16) -> bool {
    (ZONE_STREAM_BASE..=ZONE_STREAM_LAST).contains(&id)
}

/// The stream id for the zone sink at `index` in the compiled plan, or `None`
/// when the stream field is exhausted.
pub fn zone_stream(index: usize) -> Option<u16> {
    let id = u32::from(ZONE_STREAM_BASE) + index as u32;
    (id <= u32::from(ZONE_STREAM_LAST)).then_some(id as u16)
}

/// Parse a zone node endpoint. IPv4 only, like the mDNS discovery rows (Q9
/// keeps IPv6 for later): `ip:port` with a non-zero port.
pub fn parse_address(address: &str) -> Result<SocketAddr, String> {
    let address = address.trim();
    let parsed: SocketAddr = address
        .parse()
        .map_err(|_| format!("{address:?} is not an ip:port address"))?;
    if !parsed.is_ipv4() {
        return Err(format!("{address} is not an IPv4 address"));
    }
    if parsed.port() == 0 {
        return Err(format!("{address} names no port"));
    }
    Ok(parsed)
}

/// The buffer frames a declared latency means at `rate`: rounded to the
/// nearest frame and never zero.
pub fn buffer_frames(latency_ms: f64, rate: u32) -> usize {
    let frames = (latency_ms * f64::from(rate) / 1000.0).round();
    if frames.is_finite() && frames >= 1.0 {
        frames as usize
    } else {
        1
    }
}

/// A bound zone sink's destination: where the room bus is sent, at what rate
/// and channel count, and the declared latency its buffer holds.
#[derive(Clone, Debug, PartialEq)]
pub struct ZoneTarget {
    pub id: String,
    pub address: String,
    pub latency_ms: f64,
    /// The rate the node plays at: the watch (class E) is 16 kHz; the engine
    /// converts from its own rate before packetizing.
    pub rate: u32,
    /// The node's channel count: 1 for the watch, 2 for an amp.
    pub channels: usize,
    pub stream: u16,
}

/// Whether a declared latency is inside the shared sanity bound.
pub fn latency_ok(latency_ms: f64) -> bool {
    latency_ms.is_finite() && latency_ms > 0.0 && latency_ms <= ZONE_MAX_LATENCY_MS
}

/// The declared-latency placement for one zone sink: a circular delay line of
/// `buffer_frames` stereo frames.
#[derive(Clone, Debug)]
pub struct ZonePlacement {
    buffer_frames: usize,
    /// Interleaved stereo ring, exactly `buffer_frames` frames.
    ring: Vec<f32>,
    /// The frame the next block's first frame overwrites.
    cursor: usize,
    /// Frames written so far, capped at `buffer_frames`: the warm-up that makes
    /// the first `buffer_frames` output frames silence.
    filled: usize,
}

impl ZonePlacement {
    pub fn new(buffer_frames: usize) -> Self {
        let frames = buffer_frames.max(1);
        ZonePlacement {
            buffer_frames: frames,
            ring: vec![0.0; frames * 2],
            cursor: 0,
            filled: 0,
        }
    }

    pub fn buffer_frames(&self) -> usize {
        self.buffer_frames
    }

    /// Place one stereo block: the block enters the delay and the block written
    /// `buffer_frames` frames ago leaves. During the first `buffer_frames`
    /// frames the output is silence — the node hears the bus that much later —
    /// and after that every frame leaves exactly `buffer_frames` behind its
    /// entry, forever.
    pub fn place(&mut self, block: &[f32], out: &mut [f32]) {
        let frames = block.len().min(out.len()) / 2;
        for frame in 0..frames {
            let left = block[frame * 2];
            let right = block[frame * 2 + 1];
            let slot = self.cursor * 2;
            if self.filled >= self.buffer_frames {
                out[frame * 2] = self.ring[slot];
                out[frame * 2 + 1] = self.ring[slot + 1];
            } else {
                self.filled += 1;
                out[frame * 2] = 0.0;
                out[frame * 2 + 1] = 0.0;
            }
            self.ring[slot] = left;
            self.ring[slot + 1] = right;
            self.cursor = (self.cursor + 1) % self.buffer_frames;
        }
        for sample in &mut out[frames * 2..] {
            *sample = 0.0;
        }
    }
}

/// The last step before the wire for a zone: the engine's block is stereo at
/// the engine rate, while the node plays at its own declared rate and channel
/// count (the watch, E class, is 16 kHz mono — `jw_10_playback.ino`). The
/// placement still happens at the engine rate (a declared latency in ms is the
/// same number of milliseconds at any rate); this converter is a box-averaged
/// decimator (linear interpolation when the target is higher) that carries its
/// fractional phase across blocks, so a long run keeps the rate exact: 48 kHz
/// in gives 16 kHz out with three input frames per output frame and no drift.
#[derive(Clone, Debug)]
pub struct ZoneConverter {
    from_rate: u32,
    to_rate: u32,
    to_channels: usize,
    /// Pending interleaved stereo input frames at `from_rate`.
    pending: Vec<f32>,
    /// Fractional input-frame position of the next output frame.
    position: f64,
}

impl ZoneConverter {
    pub fn new(from_rate: u32, to_rate: u32, to_channels: usize) -> Self {
        ZoneConverter {
            from_rate: from_rate.max(1),
            to_rate: to_rate.max(1),
            to_channels: to_channels.clamp(1, 2),
            pending: Vec::new(),
            position: 0.0,
        }
    }

    /// Convert one stereo block at the engine rate and append the result
    /// (interleaved at `to_channels`, `to_rate`) to `out`.
    pub fn convert(&mut self, block: &[f32], out: &mut Vec<f32>) {
        self.pending.extend_from_slice(block);
        let frames = self.pending.len() / 2;
        if frames == 0 {
            return;
        }
        if self.from_rate == self.to_rate {
            for frame in 0..frames {
                let left = self.pending[frame * 2];
                let right = self.pending[frame * 2 + 1];
                if self.to_channels == 1 {
                    out.push((left + right) * 0.5);
                } else {
                    out.push(left);
                    out.push(right);
                }
            }
            self.pending.clear();
            return;
        }
        let step = f64::from(self.from_rate) / f64::from(self.to_rate);
        if step < 1.0 {
            loop {
                let start = self.position.floor() as usize;
                if start + 1 >= frames {
                    break;
                }
                let frac = (self.position - start as f64) as f32;
                let left = self.pending[start * 2] * (1.0 - frac)
                    + self.pending[(start + 1) * 2] * frac;
                let right = self.pending[start * 2 + 1] * (1.0 - frac)
                    + self.pending[(start + 1) * 2 + 1] * frac;
                if self.to_channels == 1 {
                    out.push((left + right) * 0.5);
                } else {
                    out.push(left);
                    out.push(right);
                }
                self.position += step;
            }
        } else {
            loop {
                let start = self.position.floor() as usize;
                let end = (self.position + step).ceil() as usize;
                if end == 0 {
                    break;
                }
                let last = end - 1;
                if last >= frames {
                    break;
                }
                let mut left = 0.0f32;
                let mut right = 0.0f32;
                let mut weight = 0.0f32;
                for k in start..=last {
                    let a = (k as f64).max(self.position);
                    let b = ((k + 1) as f64).min(self.position + step);
                    let w = b - a;
                    if w <= 0.0 {
                        continue;
                    }
                    left += self.pending[k * 2] * w as f32;
                    right += self.pending[k * 2 + 1] * w as f32;
                    weight += w as f32;
                }
                if weight > 0.0 {
                    left /= weight;
                    right /= weight;
                }
                if self.to_channels == 1 {
                    out.push((left + right) * 0.5);
                } else {
                    out.push(left);
                    out.push(right);
                }
                self.position += step;
            }
        }
        let consumed = self.position.floor() as usize;
        if consumed > 0 {
            let drop = consumed.min(frames);
            self.pending.drain(..drop * 2);
            self.position -= drop as f64;
        }
    }
}

/// What a zone sender has done, for a status line and for tests.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ZoneReport {
    pub datagrams: u64,
    pub frames: u64,
    pub errors: u64,
    /// Polls that found no frames waiting (the sender is idle, not broken).
    pub idle_polls: u64,
}

/// Lock-free counters the sender thread updates and anything may read.
#[derive(Debug, Default)]
pub struct ZoneCounters {
    pub datagrams: AtomicU64,
    pub frames: AtomicU64,
    pub errors: AtomicU64,
    pub idle_polls: AtomicU64,
}

impl ZoneCounters {
    pub fn snapshot(&self) -> ZoneReport {
        ZoneReport {
            datagrams: self.datagrams.load(Ordering::Relaxed),
            frames: self.frames.load(Ordering::Relaxed),
            errors: self.errors.load(Ordering::Relaxed),
            idle_polls: self.idle_polls.load(Ordering::Relaxed),
        }
    }
}

/// One zone sink's UDP sender thread.
pub struct ZoneSender {
    stop: Arc<AtomicBool>,
    counters: Arc<ZoneCounters>,
    handle: Option<JoinHandle<()>>,
}

impl ZoneSender {
    /// Start sending `consumer`'s placed stereo blocks to `target`'s address,
    /// converting from the engine's `engine_rate` to the node's declared rate
    /// and channel count. An address the kernel rejects is a start error; a
    /// send that fails later is counted and retried on the next datagram,
    /// never a stopped thread.
    pub fn start(
        target: ZoneTarget,
        consumer: Consumer,
        engine_rate: u32,
    ) -> Result<ZoneSender, String> {
        let address = parse_address(&target.address)?;
        let socket = UdpSocket::bind("0.0.0.0:0")
            .map_err(|error| format!("cannot open the zone socket: {error}"))?;
        let stop = Arc::new(AtomicBool::new(false));
        let counters = Arc::new(ZoneCounters::default());
        let thread_stop = Arc::clone(&stop);
        let thread_counters = Arc::clone(&counters);
        let handle = thread::Builder::new()
            .name(format!("jawn-audio-zone-{}", target.id))
            .spawn(move || {
                run_zone_sender(
                    target,
                    address,
                    socket,
                    consumer,
                    engine_rate,
                    thread_stop,
                    thread_counters,
                )
            })
            .map_err(|error| format!("cannot start the zone sender thread: {error}"))?;
        Ok(ZoneSender {
            stop,
            counters,
            handle: Some(handle),
        })
    }

    /// The live counters, for a status read that does not own the sender.
    pub fn counters(&self) -> Arc<ZoneCounters> {
        Arc::clone(&self.counters)
    }

    /// Ask the thread to finish and wait for it.
    pub fn stop(&mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

impl Drop for ZoneSender {
    fn drop(&mut self) {
        self.stop();
    }
}

fn run_zone_sender(
    target: ZoneTarget,
    address: SocketAddr,
    socket: UdpSocket,
    consumer: Consumer,
    engine_rate: u32,
    stop: Arc<AtomicBool>,
    counters: Arc<ZoneCounters>,
) {
    let channels = target.channels.clamp(1, 2);
    let engine_block = ZONE_DATAGRAM_FRAMES * 2;
    let wire_block = ZONE_DATAGRAM_FRAMES * channels;
    let payload_len = ZONE_DATAGRAM_FRAMES * channels * 2;
    let mut pop_buf = vec![0.0f32; engine_block];
    let mut converted: Vec<f32> = Vec::with_capacity(engine_block * 2);
    let mut wire: Vec<f32> = Vec::with_capacity(wire_block * 2);
    let mut payload: Vec<u8> = Vec::with_capacity(payload_len);
    let mut datagram = vec![0u8; HEADER_LEN + payload_len];
    let mut converter = ZoneConverter::new(engine_rate, target.rate, channels);
    let codec = if target.rate == 16_000 {
        Codec::Pcm16k
    } else {
        Codec::Pcm16
    };
    let mut seq: u32 = 0;
    let mut master: u64 = 0;

    while !stop.load(Ordering::Acquire) {
        let got = consumer.pop(&mut pop_buf);
        if got == 0 {
            counters.idle_polls.fetch_add(1, Ordering::Relaxed);
            thread::sleep(Duration::from_millis(1));
            continue;
        }
        converted.clear();
        converter.convert(&pop_buf[..got * 2], &mut converted);
        wire.extend_from_slice(&converted);
        while wire.len() >= wire_block {
            payload.clear();
            for sample in &wire[..wire_block] {
                payload.extend_from_slice(&to_i16(*sample).to_le_bytes());
            }
            wire.drain(..wire_block);
            let header = Header {
                codec,
                flags: 0,
                session: 0,
                stream: target.stream,
                channels: channels as u8,
                seq,
                master_sample: master,
            };
            match encode_datagram(&mut datagram, &header, &payload) {
                Ok(len) => match socket.send_to(&datagram[..len], address) {
                    Ok(_) => {
                        counters.datagrams.fetch_add(1, Ordering::Relaxed);
                        counters
                            .frames
                            .fetch_add(ZONE_DATAGRAM_FRAMES as u64, Ordering::Relaxed);
                    }
                    Err(_) => {
                        counters.errors.fetch_add(1, Ordering::Relaxed);
                    }
                },
                Err(_) => {
                    counters.errors.fetch_add(1, Ordering::Relaxed);
                }
            }
            seq = seq.wrapping_add(1);
            master = master.wrapping_add(ZONE_DATAGRAM_FRAMES as u64);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::monbus::MonitorBus;

    fn ramp(from: usize, frames: usize) -> Vec<f32> {
        let mut block = Vec::with_capacity(frames * 2);
        for frame in from..from + frames {
            block.push(frame as f32);
            block.push(-(frame as f32));
        }
        block
    }

    #[test]
    fn a_zone_stream_lives_above_the_peer_streams() {
        assert!(is_zone_stream(zone_stream(0).unwrap()));
        assert_eq!(zone_stream(0), Some(ZONE_STREAM_BASE));
        assert_eq!(zone_stream(1), Some(ZONE_STREAM_BASE + 1));
        assert!(!is_zone_stream(0x1000));
        assert!(!is_zone_stream(ZONE_STREAM_LAST + 1));
        assert!(zone_stream(usize::from(ZONE_STREAM_LAST) + 100).is_none());
    }

    #[test]
    fn an_address_must_be_ipv4_with_a_port() {
        assert!(parse_address("192.168.1.50:7060").is_ok());
        assert!(parse_address("5000").is_err());
        assert!(parse_address("example.com:7060").is_err());
        assert!(parse_address("::1:7060").is_err());
        assert!(parse_address("192.168.1.50:0").is_err());
    }

    #[test]
    fn the_declared_latency_is_a_frame_count_and_its_sanity_bound() {
        assert_eq!(buffer_frames(50.0, 48_000), 2_400);
        assert_eq!(buffer_frames(80.0, 48_000), 3_840);
        assert_eq!(buffer_frames(0.0, 48_000), 1);
        assert!(latency_ok(50.0));
        assert!(latency_ok(30.0));
        assert!(latency_ok(80.0));
        assert!(!latency_ok(0.0));
        assert!(!latency_ok(-1.0));
        assert!(!latency_ok(2_001.0));
        assert!(!latency_ok(f64::NAN));
    }

    #[test]
    fn the_placement_delays_the_bus_by_exactly_the_declared_buffer() {
        let mut placement = ZonePlacement::new(4);
        let mut out = vec![0.0f32; 8];
        // Two frames in, four frames of silence out while the buffer fills.
        placement.place(&ramp(0, 2), &mut out);
        assert_eq!(out[..4], [0.0, 0.0, 0.0, 0.0]);
        placement.place(&ramp(2, 2), &mut out);
        assert_eq!(out[..4], [0.0, 0.0, 0.0, 0.0]);
        // Now frames 0 and 1 leave, then 2 and 3.
        placement.place(&ramp(4, 2), &mut out);
        assert_eq!(out[..4], [0.0, 0.0, 1.0, -1.0]);
        placement.place(&ramp(6, 2), &mut out);
        assert_eq!(out[..4], [2.0, -2.0, 3.0, -3.0]);
    }

    #[test]
    fn the_placement_never_drifts_over_a_long_run() {
        let latency = 2_400;
        let period = 192;
        let mut placement = ZonePlacement::new(latency);
        let mut out = vec![0.0f32; period * 2];
        let mut input = Vec::new();
        let mut output = Vec::new();
        let blocks = 40;
        for block in 0..blocks {
            let source = ramp(block * period, period);
            input.extend_from_slice(&source);
            placement.place(&source, &mut out);
            output.extend_from_slice(&out);
        }
        // Every output frame is the input frame `latency` earlier; the first
        // `latency` frames are the warm-up silence.
        assert!(output[..latency * 2].iter().all(|sample| *sample == 0.0));
        let total = blocks * period;
        for frame in latency..total {
            assert_eq!(output[frame * 2], input[(frame - latency) * 2], "frame {frame}");
            assert_eq!(
                output[frame * 2 + 1],
                input[(frame - latency) * 2 + 1],
                "frame {frame} right"
            );
        }
    }

    #[test]
    fn a_sender_sends_pcm16_datagrams_on_the_zone_stream() {
        let socket = UdpSocket::bind("127.0.0.1:0").expect("bind receiver");
        socket
            .set_read_timeout(Some(Duration::from_secs(3)))
            .expect("timeout");
        let address = socket.local_addr().expect("local address").to_string();
        let (producer, consumer) = MonitorBus::new(crate::monbus::MIN_FRAMES);
        let target = ZoneTarget {
            id: "amp1".to_string(),
            address,
            latency_ms: 50.0,
            rate: 48_000,
            channels: 2,
            stream: ZONE_STREAM_BASE,
        };
        let sender = ZoneSender::start(target, consumer, 48_000).expect("start sender");
        let block = ramp(0, ZONE_DATAGRAM_FRAMES);
        assert_eq!(producer.push(&block), 0, "the ring accepted the block");
        let mut buf = [0u8; 2048];
        let (len, _from) = socket.recv_from(&mut buf).expect("a datagram arrived");
        let (header, offset) = crate::decode(&buf[..len]).expect("header");
        assert_eq!(header.codec, Codec::Pcm16);
        assert_eq!(header.stream, ZONE_STREAM_BASE);
        assert_eq!(header.session, 0);
        assert_eq!(header.channels, 2);
        assert_eq!(header.seq, 0);
        assert_eq!(header.master_sample, 0);
        assert_eq!(len, HEADER_LEN + ZONE_DATAGRAM_FRAMES * 2 * 2);
        // The payload is the block's first frames at PCM16 scale: frame 0 is
        // (0, 0), frame 1 is (1, -1).
        let sample = |index: usize| {
            i16::from_le_bytes([buf[offset + index * 2], buf[offset + index * 2 + 1]])
        };
        assert_eq!(sample(0), 0, "frame 0 left");
        assert_eq!(sample(1), 0, "frame 0 right");
        assert_eq!(sample(2), to_i16(1.0), "frame 1 left");
        assert_eq!(sample(3), to_i16(-1.0), "frame 1 right");
        // recv_from can return before the sender thread has bumped its
        // counters: wait briefly for them instead of racing the kernel.
        let mut report = sender.counters().snapshot();
        for _ in 0..200 {
            if report.frames >= ZONE_DATAGRAM_FRAMES as u64 {
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
            report = sender.counters().snapshot();
        }
        assert_eq!(report.datagrams, 1);
        assert_eq!(report.frames, ZONE_DATAGRAM_FRAMES as u64);
        assert_eq!(report.errors, 0);
    }

    #[test]
    fn the_watch_gets_the_bus_resampled_to_16k_mono() {
        let socket = UdpSocket::bind("127.0.0.1:0").expect("bind receiver");
        socket
            .set_read_timeout(Some(Duration::from_secs(3)))
            .expect("timeout");
        let address = socket.local_addr().expect("local address").to_string();
        let (producer, consumer) = MonitorBus::new(crate::monbus::MIN_FRAMES);
        let target = ZoneTarget {
            id: "watch1".to_string(),
            address,
            latency_ms: 80.0,
            rate: 16_000,
            channels: 1,
            stream: zone_stream(2).unwrap(),
        };
        let sender = ZoneSender::start(target, consumer, 48_000).expect("start sender");
        // Three engine frames per watch frame: 768 engine frames are 256
        // watch frames, one datagram.
        let mut block = vec![0.5f32; ZONE_DATAGRAM_FRAMES * 3 * 2];
        for frame in block.chunks_mut(2) {
            frame[1] = 0.25;
        }
        assert_eq!(producer.push(&block), 0);
        let mut buf = [0u8; 2048];
        let (len, _from) = socket.recv_from(&mut buf).expect("a datagram arrived");
        let (header, offset) = crate::decode(&buf[..len]).expect("header");
        assert_eq!(header.codec, Codec::Pcm16k, "the watch feed is 16 kHz PCM");
        assert_eq!(header.channels, 1);
        assert_eq!(header.stream, zone_stream(2).unwrap());
        assert_eq!(len, HEADER_LEN + ZONE_DATAGRAM_FRAMES * 2);
        let sample = i16::from_le_bytes([buf[offset], buf[offset + 1]]);
        // (0.5 + 0.25) / 2 = 0.375 of full scale.
        let expected = (0.375f32 * 32_767.0).round() as i16;
        assert!((sample - expected).abs() <= 1, "{sample} vs {expected}");
        let mut sent = sender.counters().snapshot().frames;
        for _ in 0..200 {
            if sent >= ZONE_DATAGRAM_FRAMES as u64 {
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
            sent = sender.counters().snapshot().frames;
        }
        assert_eq!(sent, ZONE_DATAGRAM_FRAMES as u64);
        drop(sender);
    }

    #[test]
    fn the_converter_decimates_48k_to_16k_without_drift() {
        let mut converter = ZoneConverter::new(48_000, 16_000, 1);
        let mut out: Vec<f32> = Vec::new();
        let block = vec![0.25f32; 2 * 100];
        for _ in 0..30 {
            converter.convert(&block, &mut out);
        }
        // 3000 input frames are exactly 1000 output frames, even across
        // blocks that are not a whole number of output frames.
        assert_eq!(out.len(), 1000);
        assert!(out.iter().all(|s| (*s - 0.25).abs() < 1e-6));
    }

    #[test]
    fn the_converter_averages_across_the_step_window() {
        let mut converter = ZoneConverter::new(48_000, 16_000, 1);
        let mut out: Vec<f32> = Vec::new();
        let mut block = Vec::new();
        for frame in 0..60 {
            let v = if frame % 2 == 0 { 0.0f32 } else { 1.0 };
            block.push(v);
            block.push(v);
        }
        converter.convert(&block, &mut out);
        assert_eq!(out.len(), 20, "20 windows of 3 frames in 60 input frames");
        for (i, v) in out.iter().enumerate() {
            let want = if i % 2 == 0 { 1.0 / 3.0 } else { 2.0 / 3.0 };
            assert!((*v - want).abs() < 1e-5, "frame {i}: {v} want {want}");
        }
    }

    #[test]
    fn a_stopped_sender_leaves_its_thread() {
        let (producer, consumer) = MonitorBus::new(crate::monbus::MIN_FRAMES);
        let target = ZoneTarget {
            id: "amp1".to_string(),
            address: "127.0.0.1:9".to_string(),
            latency_ms: 50.0,
            rate: 48_000,
            channels: 2,
            stream: ZONE_STREAM_BASE,
        };
        let mut sender = ZoneSender::start(target, consumer, 48_000).expect("start sender");
        let _ = producer;
        sender.stop();
        // A second stop is a no-op and the sender never panicked.
        sender.stop();
    }
}

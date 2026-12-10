//! Where frames go.
//!
//! A [`Sink`] is the back of the frame graph. Three sinks live here: a PNG file
//! writer, so a plan can be eyeballed without a decoder, a loopback preview
//! that streams raw RGBA frames to one local client, and a loopback broadcast
//! that fans the same frames out to several local viewers. All use only the
//! standard library.
//!
//! The PNG encoder is deliberately small: RGBA8, filter type 0 on every row,
//! and a zlib stream made of stored (uncompressed) DEFLATE blocks. That is the
//! simplest stream a PNG reader accepts, and it keeps this crate dependency-free;
//! a later sink can add a real encoder behind the same trait.
//!
//! [`PreviewSink`] is the first loopback shape from `docs/video-engine.md` §4.4:
//! a fixed 32-byte header and the frame's pixels, raw. A WebSocket adapter and a
//! compressed broadcast sink implement [`Sink`] the same way; the GStreamer
//! encoder is an adapter, not part of this module.

use std::fmt;
use std::fs;
use std::io::{BufWriter, Read, Write};
use std::net::{Ipv4Addr, SocketAddr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{sync_channel, Receiver, SyncSender};
use std::thread::JoinHandle;
use std::time::Duration;

use crate::hwaccel::{self, HwEncoder};
use crate::source::FrameRate;
use crate::{Frame, PixelFormat, BYTES_PER_PIXEL};

/// The eight-byte PNG signature.
const PNG_SIGNATURE: [u8; 8] = [0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A];

/// Why a sink could not write a frame.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SinkError {
    /// The file or directory operation failed. The text names the path.
    Io(String),
    /// The frame cannot be represented by this sink.
    InvalidFrame(String),
    /// `write` was called after `finish`.
    AlreadyFinished,
    /// The recording could not be started, written or finalized.
    Record(String),
}

impl fmt::Display for SinkError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            SinkError::Io(message) => write!(f, "sink I/O failed: {message}"),
            SinkError::InvalidFrame(message) => write!(f, "sink rejected the frame: {message}"),
            SinkError::AlreadyFinished => write!(f, "sink is already finished"),
            SinkError::Record(message) => write!(f, "recording failed: {message}"),
        }
    }
}

impl std::error::Error for SinkError {}

/// The back of the frame graph.
pub trait Sink {
    /// The wire name, for a status line and a saved plan.
    fn name(&self) -> &'static str;

    /// Write or publish one frame. The sink may borrow it for the call only.
    fn write(&mut self, frame: &Frame) -> Result<(), SinkError>;

    /// A discontinuity in the program timeline, such as an in-place seek.
    ///
    /// The next frame written restarts the media timeline at zero. A sink
    /// that keys its state to one continuous timeline may discard that state
    /// here; the default keeps everything, which is right for independent
    /// frames (PNG, MJPEG) and for a recording whose file spans the jump.
    ///
    /// `start_seconds` is where the program resumed in its source file, so a
    /// sink that muxes the source's audio can seek it to the same place. The
    /// first timeline begins at zero.
    fn discontinuity(&mut self, _start_seconds: f64) {}

    /// Apply a new MJPEG broadcast quality profile. A sink other than a
    /// broadcast ignores it; a broadcast drops only its encoder and reports
    /// true, keeping its listener and viewers.
    fn set_broadcast_profile(&mut self, _profile: BroadcastProfile) -> bool {
        false
    }

    /// Flush and release the sink. Calling it twice is allowed.
    fn finish(&mut self) -> Result<(), SinkError>;
}

/// Encode one [`Frame`] as a complete PNG file.
///
/// The stream is valid PNG but stores the pixels uncompressed; it is meant for
/// a still or a short preview, not for size. Rejects an empty picture and any
/// format other than RGBA8.
pub fn encode_png(frame: &Frame) -> Result<Vec<u8>, SinkError> {
    if frame.width() == 0 || frame.height() == 0 {
        return Err(SinkError::InvalidFrame(
            "PNG needs a non-zero width and height".to_string(),
        ));
    }
    match frame.format() {
        PixelFormat::Rgba8 => {}
    }

    let width = frame.width();
    let height = frame.height();
    let row_bytes = (width as usize)
        .checked_mul(BYTES_PER_PIXEL)
        .ok_or_else(|| SinkError::InvalidFrame("row size overflows usize".to_string()))?;
    let raw_len = row_bytes
        .checked_add(1)
        .and_then(|row| row.checked_mul(height as usize))
        .ok_or_else(|| SinkError::InvalidFrame("image size overflows usize".to_string()))?;

    // Each row is filter byte 0 followed by the visible RGBA bytes. Padding in
    // the frame's stride is deliberately not written.
    let mut raw = Vec::with_capacity(raw_len);
    for y in 0..height {
        raw.push(0);
        raw.extend_from_slice(&frame.row(y)[..row_bytes]);
    }

    let idat = zlib_stored(&raw);
    let mut png = Vec::with_capacity(8 + 25 + 12 + idat.len() + 12);
    png.extend_from_slice(&PNG_SIGNATURE);

    let mut ihdr = Vec::with_capacity(13);
    ihdr.extend_from_slice(&width.to_be_bytes());
    ihdr.extend_from_slice(&height.to_be_bytes());
    ihdr.push(8); // bit depth
    ihdr.push(6); // colour type: truecolour with alpha
    ihdr.push(0); // compression: DEFLATE
    ihdr.push(0); // filter method: adaptive
    ihdr.push(0); // interlace: none
    write_chunk(&mut png, b"IHDR", &ihdr)?;
    write_chunk(&mut png, b"IDAT", &idat)?;
    write_chunk(&mut png, b"IEND", &[])?;
    Ok(png)
}

/// A sink that writes one PNG per frame into a directory.
///
/// Frames are named `<prefix>_000000.png`, `<prefix>_000001.png`, and so on.
/// The directory is created on the first write, so the sink itself cannot fail
/// before a frame arrives.
#[derive(Clone, Debug)]
pub struct PngFileSink {
    directory: PathBuf,
    prefix: String,
    next_index: u64,
    finished: bool,
}

impl PngFileSink {
    /// Write into `directory` with the given filename prefix.
    pub fn new(directory: impl Into<PathBuf>, prefix: impl Into<String>) -> Self {
        Self {
            directory: directory.into(),
            prefix: prefix.into(),
            next_index: 0,
            finished: false,
        }
    }

    /// The directory this sink writes into.
    pub fn directory(&self) -> &Path {
        &self.directory
    }

    /// The path frame `index` will use.
    pub fn path_for(&self, index: u64) -> PathBuf {
        self.directory
            .join(format!("{}_{:06}.png", self.prefix, index))
    }

    /// The path the next written frame will use.
    pub fn next_path(&self) -> PathBuf {
        self.path_for(self.next_index)
    }

    /// How many frames have been written.
    pub fn written(&self) -> u64 {
        self.next_index
    }
}

impl Sink for PngFileSink {
    fn name(&self) -> &'static str {
        "png-file"
    }

    fn write(&mut self, frame: &Frame) -> Result<(), SinkError> {
        if self.finished {
            return Err(SinkError::AlreadyFinished);
        }
        let bytes = encode_png(frame)?;
        let path = self.next_path();
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)
                .map_err(|error| SinkError::Io(format!("create {}: {error}", parent.display())))?;
        }
        fs::write(&path, &bytes)
            .map_err(|error| SinkError::Io(format!("write {}: {error}", path.display())))?;
        self.next_index += 1;
        Ok(())
    }

    fn finish(&mut self) -> Result<(), SinkError> {
        self.finished = true;
        Ok(())
    }
}

/// Wrap `raw` in a zlib stream whose DEFLATE blocks are stored uncompressed.
fn zlib_stored(raw: &[u8]) -> Vec<u8> {
    // CMF=0x78 (DEFLATE, 32 KiB window), FLG=0x01 (fastest); the two-byte
    // header is a multiple of 31, as zlib requires.
    let mut out = Vec::with_capacity(raw.len() + raw.len() / 65_535 * 5 + 6);
    out.push(0x78);
    out.push(0x01);

    let mut chunks = raw.chunks(65_535).peekable();
    if chunks.peek().is_none() {
        // A final, empty stored block.
        out.push(0x01);
        out.extend_from_slice(&[0x00, 0x00, 0xFF, 0xFF]);
    } else {
        while let Some(chunk) = chunks.next() {
            let last = chunks.peek().is_none();
            out.push(if last { 0x01 } else { 0x00 });
            let len = chunk.len() as u16;
            out.extend_from_slice(&len.to_le_bytes());
            out.extend_from_slice(&(!len).to_le_bytes());
            out.extend_from_slice(chunk);
        }
    }

    out.extend_from_slice(&adler32(raw).to_be_bytes());
    out
}

/// Write one PNG chunk: big-endian length, type, data, CRC over type and data.
fn write_chunk(out: &mut Vec<u8>, kind: &[u8; 4], data: &[u8]) -> Result<(), SinkError> {
    let len = u32::try_from(data.len())
        .map_err(|_| SinkError::InvalidFrame("PNG chunk exceeds 4 GiB".to_string()))?;
    out.extend_from_slice(&len.to_be_bytes());
    out.extend_from_slice(kind);
    out.extend_from_slice(data);

    let mut crc = crc32_update(0xFFFF_FFFF, kind);
    crc = crc32_update(crc, data);
    out.extend_from_slice(&(!crc).to_be_bytes());
    Ok(())
}

/// CRC-32/ISO-HDLC (the polynomial PNG uses), continued from `crc`.
fn crc32_update(mut crc: u32, bytes: &[u8]) -> u32 {
    for &byte in bytes {
        crc ^= u32::from(byte);
        for _ in 0..8 {
            crc = if crc & 1 != 0 {
                (crc >> 1) ^ 0xEDB8_8320
            } else {
                crc >> 1
            };
        }
    }
    crc
}

/// Adler-32 of the uncompressed data, as the zlib trailer requires.
fn adler32(bytes: &[u8]) -> u32 {
    const MOD_ADLER: u32 = 65_521;
    let mut a = 1u32;
    let mut b = 0u32;
    for &byte in bytes {
        a = (a + u32::from(byte)) % MOD_ADLER;
        b = (b + a) % MOD_ADLER;
    }
    (b << 16) | a
}

/// The four-byte magic every preview frame starts with.
pub const PREVIEW_MAGIC: [u8; 4] = *b"JVID";

/// The preview framing version. A reader rejects a version it does not know.
pub const PREVIEW_VERSION: u16 = 1;

/// Bytes before a preview frame's pixels.
pub const PREVIEW_HEADER_LEN: usize = 32;

/// The fixed 32-byte header in front of one preview frame.
///
/// The layout is big-endian and fixed width: magic, version, flags, width,
/// height, stride, sequence and the frame's nanosecond `pts`. It is the raw
/// RGBA loopback shape from `docs/video-engine.md` §4.4 — simple enough for a
/// browser adapter to read without a container parser.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PreviewHeader {
    /// Visible width in pixels.
    pub width: u32,
    /// Visible height in pixels.
    pub height: u32,
    /// Bytes per row, matching [`Frame::stride`].
    pub stride: u32,
    /// The frame's ordinal on this sink, starting at zero.
    pub sequence: u32,
    /// The frame's presentation timestamp in nanoseconds.
    pub pts: i64,
}

impl PreviewHeader {
    /// Encode the header for the wire.
    pub fn to_bytes(self) -> [u8; PREVIEW_HEADER_LEN] {
        let mut out = [0u8; PREVIEW_HEADER_LEN];
        out[0..4].copy_from_slice(&PREVIEW_MAGIC);
        out[4..6].copy_from_slice(&PREVIEW_VERSION.to_be_bytes());
        // 6..8 are flags, reserved and zero for now.
        out[8..12].copy_from_slice(&self.width.to_be_bytes());
        out[12..16].copy_from_slice(&self.height.to_be_bytes());
        out[16..20].copy_from_slice(&self.stride.to_be_bytes());
        out[20..24].copy_from_slice(&self.sequence.to_be_bytes());
        out[24..32].copy_from_slice(&self.pts.to_be_bytes());
        out
    }

    /// Decode a header, rejecting a bad magic or an unknown version.
    pub fn from_bytes(bytes: &[u8]) -> Result<Self, SinkError> {
        if bytes.len() < PREVIEW_HEADER_LEN {
            return Err(SinkError::InvalidFrame(format!(
                "preview header needs {PREVIEW_HEADER_LEN} bytes, got {}",
                bytes.len()
            )));
        }
        if &bytes[0..4] != &PREVIEW_MAGIC {
            return Err(SinkError::InvalidFrame(
                "preview header magic is not JVID".to_string(),
            ));
        }
        let version = u16::from_be_bytes([bytes[4], bytes[5]]);
        if version != PREVIEW_VERSION {
            return Err(SinkError::InvalidFrame(format!(
                "preview header version {version} is not {PREVIEW_VERSION}"
            )));
        }
        Ok(Self {
            width: u32::from_be_bytes(bytes[8..12].try_into().expect("four bytes")),
            height: u32::from_be_bytes(bytes[12..16].try_into().expect("four bytes")),
            stride: u32::from_be_bytes(bytes[16..20].try_into().expect("four bytes")),
            sequence: u32::from_be_bytes(bytes[20..24].try_into().expect("four bytes")),
            pts: i64::from_be_bytes(bytes[24..32].try_into().expect("eight bytes")),
        })
    }

    /// The number of pixel bytes that follow, or `None` on overflow.
    pub fn frame_len(self) -> Option<usize> {
        (self.stride as usize).checked_mul(self.height as usize)
    }
}

/// A best-effort loopback preview: one client, raw RGBA frames.
///
/// The sink binds `127.0.0.1`; a connected client receives a [`PreviewHeader`]
/// then the frame's `stride * height` bytes. Raw RGBA is the first loopback
/// shape in the design (§4.4) because loopback has the bandwidth and it needs
/// no encoder. A slow or dead client never stops the graph: the frame is
/// dropped, the client is released, and the next client may attach. A
/// WebSocket adapter can wrap this framing later without changing the graph.
pub struct PreviewSink {
    listener: TcpListener,
    client: Option<TcpStream>,
    sequence: u32,
    finished: bool,
}

impl PreviewSink {
    /// Bind `127.0.0.1:port`; port `0` asks the OS for a free one.
    pub fn bind(port: u16) -> Result<Self, SinkError> {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, port))
            .map_err(|error| SinkError::Io(format!("bind preview on 127.0.0.1:{port}: {error}")))?;
        listener
            .set_nonblocking(true)
            .map_err(|error| SinkError::Io(format!("preview listener: {error}")))?;
        Ok(Self {
            listener,
            client: None,
            sequence: 0,
            finished: false,
        })
    }

    /// Bind a free loopback port.
    pub fn bind_loopback() -> Result<Self, SinkError> {
        Self::bind(0)
    }

    /// The address a client should connect to.
    pub fn local_addr(&self) -> Result<SocketAddr, SinkError> {
        self.listener
            .local_addr()
            .map_err(|error| SinkError::Io(format!("preview address: {error}")))
    }

    /// True while a client is attached.
    pub fn has_client(&self) -> bool {
        self.client.is_some()
    }

    /// The sequence number the next written frame will carry.
    pub fn sequence(&self) -> u32 {
        self.sequence
    }

    /// Accept a pending client, if any. Returns whether one is attached.
    ///
    /// The listener is non-blocking, so a caller that wants to wait can poll
    /// this until it returns `true`. [`Sink::write`] calls it once per frame.
    pub fn accept_client(&mut self) -> Result<bool, SinkError> {
        match self.listener.accept() {
            Ok((stream, _)) => {
                let _ = stream.set_nodelay(true);
                let _ = stream.set_write_timeout(Some(Duration::from_millis(250)));
                self.client = Some(stream);
                Ok(true)
            }
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                Ok(self.client.is_some())
            }
            Err(error) => Err(SinkError::Io(format!("preview accept: {error}"))),
        }
    }
}

impl Sink for PreviewSink {
    fn name(&self) -> &'static str {
        "preview"
    }

    fn write(&mut self, frame: &Frame) -> Result<(), SinkError> {
        if self.finished {
            return Err(SinkError::AlreadyFinished);
        }
        self.accept_client()?;
        let stride = u32::try_from(frame.stride())
            .map_err(|_| SinkError::InvalidFrame("stride exceeds u32".to_string()))?;
        let Some(client) = self.client.as_mut() else {
            return Ok(());
        };
        let header = PreviewHeader {
            width: frame.width(),
            height: frame.height(),
            stride,
            sequence: self.sequence,
            pts: frame.pts(),
        };
        let result = client
            .write_all(&header.to_bytes())
            .and_then(|_| client.write_all(frame.data()));
        if result.is_err() {
            // A preview is best effort: drop the client and keep rendering.
            self.client = None;
            return Ok(());
        }
        self.sequence = self.sequence.wrapping_add(1);
        Ok(())
    }

    fn finish(&mut self) -> Result<(), SinkError> {
        self.finished = true;
        self.client = None;
        Ok(())
    }
}

/// The wire format a [`BroadcastSink`] publishes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BroadcastFormat {
    /// Raw RGBA behind a [`PreviewHeader`] (the original shape).
    Jvid,
    /// Motion-JPEG: each complete JPEG behind a 16-byte MVID header.
    Mjpeg,
}

impl BroadcastFormat {
    /// The wire name, for a saved plan and a status line.
    pub fn as_str(self) -> &'static str {
        match self {
            BroadcastFormat::Jvid => "jvid",
            BroadcastFormat::Mjpeg => "mjpeg",
        }
    }

    /// Parse the wire name. Only `"jvid"` and `"mjpeg"` are accepted.
    pub fn from_wire(name: &str) -> Option<Self> {
        match name {
            "jvid" => Some(BroadcastFormat::Jvid),
            "mjpeg" => Some(BroadcastFormat::Mjpeg),
            _ => None,
        }
    }
}

/// The MVID magic, little-endian on the wire (`b"DIVM"`).
const MJPEG_MAGIC: u32 = 0x4D56_4944;

/// The MVID header: magic, media seconds as f64, sequence as u32.
const MJPEG_HEADER_LEN: usize = 16;

/// A JPEG with no EOI by this size is treated as a desynchronized stream.
const MJPEG_MAX_JPEG_BYTES: usize = 32 * 1024 * 1024;

/// The most viewers one [`BroadcastSink`] keeps attached.
pub const BROADCAST_MAX_CLIENTS: usize = 16;

/// A best-effort loopback broadcast: many clients, raw RGBA or MJPEG frames.
///
/// With [`BroadcastFormat::Jvid`] the wire shape is [`PreviewSink`]'s, unchanged:
/// a [`PreviewHeader`] then the frame's `stride * height` bytes. With
/// [`BroadcastFormat::Mjpeg`] each frame is encoded by ffmpeg and sent as a
/// 16-byte MVID header then one complete JPEG, the shape the Music receiver
/// already decodes. The sink binds `127.0.0.1`, accepts up to
/// [`BROADCAST_MAX_CLIENTS`] viewers on a non-blocking listener, and writes the
/// same frame to every one. A viewer that is more than a frame behind keeps its
/// connection and skips frames until it catches up; a viewer whose socket fails
/// is dropped. No client is never an error. This is the source the manager's
/// `/manager/studio/video/program` route relays, one loopback connection per
/// viewer, so every viewer is independent of the preview.
pub struct BroadcastSink {
    listener: TcpListener,
    clients: Vec<BroadcastClient>,
    sequence: u32,
    finished: bool,
    format: BroadcastFormat,
    /// The MJPEG encoder's quality profile, changeable in place.
    profile: BroadcastProfile,
    /// The MJPEG encoder, spawned lazily once a viewer wants a frame.
    encoder: Option<MjpegEncoder>,
}

/// One viewer and at most one frame waiting for its socket.
///
/// A local viewer can be briefly busy (the manager opening a remote peer, for
/// one). Instead of blocking the graph or dropping the connection on the first
/// `WouldBlock`, the frame waits here; a viewer that is still behind when the
/// next frame arrives simply skips that next frame. Memory is bounded to one
/// frame per viewer.
struct BroadcastClient {
    stream: TcpStream,
    pending: Vec<u8>,
    offset: usize,
}

impl BroadcastClient {
    fn new(stream: TcpStream) -> Self {
        Self {
            stream,
            pending: Vec::new(),
            offset: 0,
        }
    }

    fn queued(&self) -> usize {
        self.pending.len().saturating_sub(self.offset)
    }

    /// Reclaim the bytes this client has already acknowledged by writing them.
    /// A long stream would otherwise keep every byte it ever sent in memory.
    fn compact(&mut self) {
        if self.offset == self.pending.len() {
            self.pending.clear();
            self.offset = 0;
        } else if self.offset >= 1 << 20 {
            self.pending.drain(..self.offset);
            self.offset = 0;
        }
    }

    /// Push the pending bytes as far as the socket takes them.
    fn write_pending(&mut self) -> Result<(), std::io::Error> {
        while self.offset < self.pending.len() {
            match self.stream.write(&self.pending[self.offset..]) {
                Ok(0) => {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::WriteZero,
                        "broadcast client closed",
                    ))
                }
                Ok(written) => self.offset += written,
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => return Ok(()),
                Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(error) => return Err(error),
            }
        }
        Ok(())
    }
}

/// The MJPEG broadcast's quality profile: ffmpeg's `-q:v` (lower is better)
/// and an output-height cap. Today's broadcast is `q: 5, height: 720`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BroadcastProfile {
    /// ffmpeg's `-q:v` value, 1 (best) to 31 (worst).
    pub q: u32,
    /// A taller source is scaled down to this height; a shorter one is never
    /// upscaled.
    pub height: u32,
}

impl Default for BroadcastProfile {
    fn default() -> Self {
        Self { q: 5, height: 720 }
    }
}

impl BroadcastProfile {
    /// The four ladder tiers. `high` is today's broadcast.
    pub fn from_name(name: &str) -> Option<Self> {
        match name {
            "high" => Some(Self { q: 5, height: 720 }),
            "medium" => Some(Self { q: 10, height: 720 }),
            "low" => Some(Self { q: 12, height: 480 }),
            "lowest" => Some(Self { q: 15, height: 360 }),
            _ => None,
        }
    }

    /// The tier name, for a status line. A profile off the ladder (an explicit
    /// `quality`/`height`) reports `custom`.
    pub fn name(&self) -> &'static str {
        match (self.q, self.height) {
            (5, 720) => "high",
            (10, 720) => "medium",
            (12, 480) => "low",
            (15, 360) => "lowest",
            _ => "custom",
        }
    }

    /// The ffmpeg scale filter for a source of `height`: cap the output when it
    /// is taller, otherwise only make the dimensions even. Never upscales.
    pub fn scale_filter(&self, height: u32) -> String {
        if self.height > 0 && self.height < height {
            format!("scale=-2:{}", self.height)
        } else {
            "scale=trunc(iw/2)*2:trunc(ih/2)*2".to_string()
        }
    }
}

/// The ffmpeg argument list for one MJPEG broadcast encoder, without the
/// program name. Pure so a test pins the q/scale contract without spawning.
fn mjpeg_arguments(width: u32, height: u32, profile: BroadcastProfile) -> Vec<String> {
    let size = format!("{width}x{height}");
    vec![
        "-nostdin".to_string(),
        "-hide_banner".to_string(),
        "-loglevel".to_string(),
        "error".to_string(),
        "-f".to_string(),
        "rawvideo".to_string(),
        "-pix_fmt".to_string(),
        "rgba".to_string(),
        "-s".to_string(),
        size,
        "-r".to_string(),
        "25".to_string(),
        "-i".to_string(),
        "pipe:0".to_string(),
        "-an".to_string(),
        "-vf".to_string(),
        profile.scale_filter(height),
        "-c:v".to_string(),
        "mjpeg".to_string(),
        "-q:v".to_string(),
        profile.q.to_string(),
        "-f".to_string(),
        "image2pipe".to_string(),
        "pipe:1".to_string(),
    ]
}

/// One ffmpeg process turning raw RGBA into a stream of complete JPEGs.
///
/// The reader thread splits ffmpeg's stdout on JPEG SOI/EOI pairs and hands
/// each complete image to the sink over a two-slot channel. A full channel
/// drops the image instead of blocking ffmpeg or the frame graph; the sink
/// picks up whatever is ready when it next writes.
struct MjpegEncoder {
    child: Child,
    stdin: Option<BufWriter<std::process::ChildStdin>>,
    jpegs: Receiver<Vec<u8>>,
    reader: Option<JoinHandle<()>>,
    width: u32,
    height: u32,
    profile: BroadcastProfile,
}

impl MjpegEncoder {
    fn spawn(width: u32, height: u32, profile: BroadcastProfile) -> Result<Self, SinkError> {
        let mut child = Command::new("ffmpeg")
            .args(mjpeg_arguments(width, height, profile))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|error| {
                SinkError::Record(format!(
                    "could not start ffmpeg for the MJPEG broadcast: {error}"
                ))
            })?;
        let Some(stdin) = child.stdin.take() else {
            let _ = child.kill();
            let _ = child.wait();
            return Err(SinkError::Record(
                "ffmpeg did not provide a stdin pipe for the MJPEG broadcast".to_string(),
            ));
        };
        let Some(stdout) = child.stdout.take() else {
            let _ = child.kill();
            let _ = child.wait();
            return Err(SinkError::Record(
                "ffmpeg did not provide a stdout pipe for the MJPEG broadcast".to_string(),
            ));
        };
        let (sender, jpegs) = sync_channel(2);
        let reader = std::thread::spawn(move || read_mjpeg_stream(stdout, sender));
        Ok(Self {
            child,
            stdin: Some(BufWriter::with_capacity(RECORD_BUFFER_BYTES, stdin)),
            jpegs,
            reader: Some(reader),
            width,
            height,
            profile,
        })
    }

    /// Pack only the visible row bytes and hand ffmpeg one whole frame.
    fn write(&mut self, frame: &Frame) -> Result<(), SinkError> {
        let row_bytes = self.width as usize * BYTES_PER_PIXEL;
        let stdin = self.stdin.as_mut().ok_or(SinkError::AlreadyFinished)?;
        for y in 0..self.height {
            stdin
                .write_all(&frame.row(y)[..row_bytes])
                .map_err(|error| {
                    SinkError::Record(format!(
                        "could not write frame to the MJPEG encoder: {error}"
                    ))
                })?;
        }
        stdin.flush().map_err(|error| {
            SinkError::Record(format!(
                "could not flush frame to the MJPEG encoder: {error}"
            ))
        })
    }

    /// Every complete JPEG encoded since the last drain.
    fn drain(&self) -> Vec<Vec<u8>> {
        self.jpegs.try_iter().collect()
    }

    /// Close stdin, kill and reap ffmpeg, and wait for the reader.
    fn finish(&mut self) {
        self.stdin = None;
        let _ = self.child.kill();
        let _ = self.child.wait();
        if let Some(reader) = self.reader.take() {
            let _ = reader.join();
        }
    }
}

impl Drop for MjpegEncoder {
    fn drop(&mut self) {
        // A dropped sink must never leave ffmpeg behind.
        self.finish();
    }
}

/// Split an ffmpeg image2pipe stream into complete JPEGs.
///
/// The reader never blocks on the sink: a full channel drops one image, which
/// the next write simply misses. FF D9 cannot occur inside entropy-coded data
/// (it is byte-stuffed or a restart marker), so the first pair after SOI is the
/// image's end.
fn read_mjpeg_stream(mut stdout: impl Read, sender: SyncSender<Vec<u8>>) {
    let mut buffer: Vec<u8> = Vec::new();
    let mut chunk = [0u8; 16 * 1024];
    // First index in `buffer` not yet ruled out as the `FF` of the current
    // JPEG's EOI. A failed search leaves only the trailing byte unverified
    // (it may be the `FF` half of an EOI straddling the next chunk), so the
    // search resumes at `len - 1` instead of rescanning a large JPEG from
    // its start on every chunk. Reset whenever bytes leave the front of the
    // buffer (an emitted JPEG, drained garbage, an oversized clear), since
    // those drains shift every index.
    let mut eoi_search_from: usize = 2;
    loop {
        match stdout.read(&mut chunk) {
            Ok(0) => break,
            Ok(read) => buffer.extend_from_slice(&chunk[..read]),
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        }
        loop {
            let Some(start) = find_jpeg_marker(&buffer, 0, 0xD8) else {
                // Keep a trailing FF: it may be the first half of the next SOI.
                let keep = buffer.last().map_or(0, |byte| usize::from(*byte == 0xFF));
                buffer.drain(..buffer.len() - keep);
                eoi_search_from = 2;
                break;
            };
            if start > 0 {
                buffer.drain(..start);
                eoi_search_from = 2;
            }
            let search_from = eoi_search_from.max(2).min(buffer.len());
            let Some(end) = find_jpeg_marker(&buffer, search_from, 0xD9) else {
                if buffer.len() > MJPEG_MAX_JPEG_BYTES {
                    buffer.clear();
                    eoi_search_from = 2;
                } else {
                    eoi_search_from = buffer.len().saturating_sub(1);
                }
                break;
            };
            let jpeg: Vec<u8> = buffer[..end + 2].to_vec();
            buffer.drain(..end + 2);
            eoi_search_from = 2;
            // The sink is behind if the channel is full; drop this image.
            let _ = sender.try_send(jpeg);
        }
    }
}

/// The first `FF <marker>` at or after `from`.
fn find_jpeg_marker(bytes: &[u8], from: usize, marker: u8) -> Option<usize> {
    if bytes.len() < 2 || from > bytes.len() - 2 {
        return None;
    }
    (from..=bytes.len() - 2).find(|&index| bytes[index] == 0xFF && bytes[index + 1] == marker)
}

impl BroadcastSink {
    /// Bind `127.0.0.1:port` with the default raw JVID wire format.
    pub fn bind(port: u16) -> Result<Self, SinkError> {
        Self::bind_with_format(port, BroadcastFormat::Jvid)
    }

    /// Bind `127.0.0.1:port` with the chosen wire format; port `0` asks the
    /// OS for a free one.
    pub fn bind_with_format(port: u16, format: BroadcastFormat) -> Result<Self, SinkError> {
        Self::bind_with_profile(port, format, BroadcastProfile::default())
    }

    /// Bind `127.0.0.1:port` with the chosen wire format and MJPEG quality
    /// profile; port `0` asks the OS for a free one.
    pub fn bind_with_profile(
        port: u16,
        format: BroadcastFormat,
        profile: BroadcastProfile,
    ) -> Result<Self, SinkError> {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, port)).map_err(|error| {
            SinkError::Io(format!("bind broadcast on 127.0.0.1:{port}: {error}"))
        })?;
        listener
            .set_nonblocking(true)
            .map_err(|error| SinkError::Io(format!("broadcast listener: {error}")))?;
        Ok(Self {
            listener,
            clients: Vec::new(),
            sequence: 0,
            finished: false,
            format,
            profile,
            encoder: None,
        })
    }

    /// Bind a free loopback port with the default raw JVID wire format.
    pub fn bind_loopback() -> Result<Self, SinkError> {
        Self::bind(0)
    }

    /// Bind a free loopback port with the chosen wire format.
    pub fn bind_loopback_with_format(format: BroadcastFormat) -> Result<Self, SinkError> {
        Self::bind_with_format(0, format)
    }

    /// The wire format this sink publishes.
    pub fn format(&self) -> BroadcastFormat {
        self.format
    }

    /// The MJPEG quality profile this sink will encode at.
    pub fn profile(&self) -> BroadcastProfile {
        self.profile
    }

    /// The address a viewer should connect to.
    pub fn local_addr(&self) -> Result<SocketAddr, SinkError> {
        self.listener
            .local_addr()
            .map_err(|error| SinkError::Io(format!("broadcast address: {error}")))
    }

    /// How many viewers are attached.
    pub fn client_count(&self) -> usize {
        self.clients.len()
    }

    /// True while at least one viewer is attached.
    pub fn has_clients(&self) -> bool {
        !self.clients.is_empty()
    }

    /// The sequence number the next written frame will carry.
    pub fn sequence(&self) -> u32 {
        self.sequence
    }

    /// Accept every waiting viewer, up to [`BROADCAST_MAX_CLIENTS`].
    ///
    /// The listener is non-blocking, so a caller that wants to wait can poll
    /// this until it sees a client. [`Sink::write`] calls it once per frame.
    pub fn accept_clients(&mut self) -> Result<(), SinkError> {
        while self.clients.len() < BROADCAST_MAX_CLIENTS {
            match self.listener.accept() {
                Ok((stream, _)) => {
                    let _ = stream.set_nodelay(true);
                    let _ = stream.set_nonblocking(true);
                    self.clients.push(BroadcastClient::new(stream));
                }
                // A transient accept failure (a peer that vanished before the
                // handshake finished) is not a reason to stop the program; the
                // next frame tries again.
                Err(_) => break,
            }
        }
        Ok(())
    }

    /// The original wire shape: a [`PreviewHeader`] then raw RGBA.
    fn write_jvid(&mut self, frame: &Frame) -> Result<(), SinkError> {
        let stride = u32::try_from(frame.stride())
            .map_err(|_| SinkError::InvalidFrame("stride exceeds u32".to_string()))?;
        let header = PreviewHeader {
            width: frame.width(),
            height: frame.height(),
            stride,
            sequence: self.sequence,
            pts: frame.pts(),
        }
        .to_bytes();

        let mut bytes = Vec::with_capacity(PREVIEW_HEADER_LEN + frame.data().len());
        bytes.extend_from_slice(&header);
        bytes.extend_from_slice(frame.data());

        // A viewer with a frame still in flight skips this one rather than
        // growing a queue; a viewer that cannot write at all is dropped.
        let mut delivered = false;
        self.clients.retain_mut(|client| {
            if client.queued() > 0 {
                if client.write_pending().is_err() {
                    return false;
                }
                if client.queued() > 0 {
                    return true;
                }
            }
            client.pending.clear();
            client.offset = 0;
            client.pending.extend_from_slice(&bytes);
            if client.write_pending().is_err() {
                return false;
            }
            if client.queued() == 0 {
                delivered = true;
            }
            true
        });
        if delivered {
            self.sequence = self.sequence.wrapping_add(1);
        }
        Ok(())
    }

    /// Feed the frame to ffmpeg and relay every JPEG it has finished as an MVID
    /// frame. The encoder is spawned lazily on the first frame a viewer asks
    /// for, and again if the frame dimensions change.
    fn write_mjpeg(&mut self, frame: &Frame) -> Result<(), SinkError> {
        match frame.format() {
            PixelFormat::Rgba8 => {}
        }
        let respawn = match self.encoder.as_ref() {
            Some(encoder) => {
                encoder.width != frame.width()
                    || encoder.height != frame.height()
                    || encoder.profile != self.profile
            }
            None => true,
        };
        if respawn {
            // Taking the old encoder drops it, which kills and reaps ffmpeg.
            self.encoder = None;
            self.encoder = Some(MjpegEncoder::spawn(
                frame.width(),
                frame.height(),
                self.profile,
            )?);
        }

        let write_result = self
            .encoder
            .as_mut()
            .expect("an encoder was just spawned")
            .write(frame);
        if let Err(error) = write_result {
            // The encoder is unusable; the next frame starts a fresh one.
            self.encoder = None;
            return Err(error);
        }

        let jpegs = self
            .encoder
            .as_ref()
            .map(MjpegEncoder::drain)
            .unwrap_or_default();
        let media = frame.pts() as f64 / 1e9;
        for jpeg in jpegs {
            let mut bytes = Vec::with_capacity(MJPEG_HEADER_LEN + jpeg.len());
            bytes.extend_from_slice(&MJPEG_MAGIC.to_le_bytes());
            bytes.extend_from_slice(&media.to_le_bytes());
            bytes.extend_from_slice(&self.sequence.to_le_bytes());
            bytes.extend_from_slice(&jpeg);

            self.clients.retain_mut(|client| {
                if client.queued() > 0 {
                    if client.write_pending().is_err() {
                        return false;
                    }
                    if client.queued() > 0 {
                        return true;
                    }
                }
                client.pending.clear();
                client.offset = 0;
                client.pending.extend_from_slice(&bytes);
                if client.write_pending().is_err() {
                    return false;
                }
                true
            });
            self.sequence = self.sequence.wrapping_add(1);
        }
        Ok(())
    }
}

impl Sink for BroadcastSink {
    fn name(&self) -> &'static str {
        "broadcast"
    }

    fn write(&mut self, frame: &Frame) -> Result<(), SinkError> {
        if self.finished {
            return Err(SinkError::AlreadyFinished);
        }
        self.accept_clients()?;
        if self.clients.is_empty() {
            // No viewer means nothing to encode: ffmpeg is neither spawned nor
            // fed while the broadcast is idle.
            return Ok(());
        }
        match self.format {
            BroadcastFormat::Jvid => self.write_jvid(frame),
            BroadcastFormat::Mjpeg => self.write_mjpeg(frame),
        }
    }

    fn finish(&mut self) -> Result<(), SinkError> {
        self.finished = true;
        self.clients.clear();
        // Dropping the encoder kills and reaps ffmpeg.
        self.encoder = None;
        Ok(())
    }

    /// Apply a new quality profile to the live MJPEG encoder. Only the encoder
    /// is dropped (and respawned on the next frame); the listener, the bound
    /// port and every viewer stay attached.
    fn set_broadcast_profile(&mut self, profile: BroadcastProfile) -> bool {
        self.profile = profile;
        self.encoder = None;
        true
    }
}

/// The container a [`StreamSink`] publishes.
///
/// Fragmented MP4 is the default and the tested path from `docs/video-engine.md`
/// §4.4: one H.264 stream a Qt WebEngine page can hand to MSE. WebM is accepted
/// for a browser that prefers it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum StreamFormat {
    /// Fragmented MP4 with H.264.
    #[default]
    Fmp4,
    /// WebM with VP9.
    Webm,
}

impl StreamFormat {
    /// The wire name, for a saved plan and a status line.
    pub fn as_str(self) -> &'static str {
        match self {
            StreamFormat::Fmp4 => "fmp4",
            StreamFormat::Webm => "webm",
        }
    }

    /// Parse the wire name. Only `"fmp4"` and `"webm"` are accepted.
    pub fn from_wire(name: &str) -> Option<Self> {
        match name {
            "fmp4" => Some(StreamFormat::Fmp4),
            "webm" => Some(StreamFormat::Webm),
            _ => None,
        }
    }
}

/// The height the live stream falls back to when the plan names no cap.
///
/// A plan's own `max_height` has already shaped the frame it hands the sink, so
/// the ceiling is plan-driven: Music's 1080p choice reaches the encoder at
/// 1920x1080, its 4K/8K tiers reach it at 2160/4320, and a plan with no cap
/// (Studio, Test, Gst) keeps the historical 1080 ceiling.
pub(crate) const DEFAULT_STREAM_MAX_HEIGHT: u32 = 1080;

/// Bytes a slow browser may fall behind before the sink disconnects it.
const STREAM_MAX_PENDING_BYTES: usize = 8 << 20;

/// The most encoder frames one `write` may repeat to fill a gap left by a
/// dropped frame. A long stall must not dump a burst of duplicates.
const STREAM_FILL_MAX: u64 = 10;

/// One chunk between ffmpeg's stdout and the sink.
const STREAM_CHUNK_BYTES: usize = 64 * 1024;

/// The smallest audio start that uses an input seek.
///
/// Below this, the muxed sound is read from the start of the file and `atrim`
/// skips the exact amount instead. An AVI's demuxer lands a small input `-ss`
/// on the next keyframe (measured ~0.48 s into the Star Trek rips), so a start
/// of 0.04 s began the sound ~0.4 s late: the picture led until a seek. A real
/// seek (>= 1 s) is accurate and cheap, so only the short head is trimmed.
const STREAM_AUDIO_SEEK_MIN_SECONDS: f64 = 1.0;

/// The GOP the live stream aims for. `frag_keyframe` emits a fragment only at a
/// keyframe, and a Music MSE client can buffer no picture past the last one, so
/// a whole-second GOP pins the overlay a fragment behind the sound. A quarter
/// second keeps the fragment cadence shorter than the browser's tolerable jitter
/// while `-maxrate` still bounds the extra keyframes.
const STREAM_GOP_MILLIS: u128 = 250;

/// The longest a fragment may wait for the next keyframe, in milliseconds.
///
/// `frag_keyframe` alone emits a fragment only at a keyframe, so a player that
/// joins just after one waits a whole `STREAM_GOP_MILLIS` for its first
/// fragment. `-frag_duration` bounds that wait without touching the 250 ms
/// keyframe cadence: measured standalone at 720p30 the first `moof` arrives
/// 275 ms after spawn at the GOP alone, 209 ms with 200 ms, and 177 ms with
/// 150 ms; a later encoder bench with the muxed audio measured ~155 ms at
/// 50 ms, and a 20 s engine-only read held 5.34 Mbit/s (gate: under 6). The
/// shorter bound is therefore pinned; it trades a few more fragment headers for
/// the shortest first fragment a seek or a late join can get.
const STREAM_FRAGMENT_MILLIS: u128 = 50;

/// The whole-number frame rate used by `-r`, and the GOP used by `-g` and
/// `-keyint_min`: the frame count nearest `STREAM_GOP_MILLIS`, at least one.
///
/// Crate-visible so the [`hwaccel`] encode probe can reproduce the live `-g`
/// value and prove the real option list works, not an approximation of it.
pub(crate) fn stream_rate(fps: FrameRate) -> (String, u32) {
    let rate = format!("{}/{}", fps.numerator, fps.denominator);
    let numerator = u128::from(fps.numerator) * STREAM_GOP_MILLIS;
    let denominator = u128::from(fps.denominator) * 1000;
    let rounded = (numerator + denominator / 2) / denominator;
    let gop = rounded.max(1);
    (rate, u32::try_from(gop).unwrap_or(u32::MAX))
}

/// How many encoder frames to write for a frame at `pts` so the rawvideo
/// count stays on the source timeline.
///
/// The stream encoder timestamps rawvideo by count, not by the frame's PTS. In
/// master-clock mode the worker drops frames to keep up with the sound, so a
/// skipped frame would shorten the picture's timeline and drift from the muxed
/// audio. Repeat the current frame for each skipped slot. A gap larger than
/// [`STREAM_FILL_MAX`] is capped so a long stall cannot dump a burst.
fn stream_fill(origin: i64, pts: i64, fps: FrameRate, written: u64) -> u64 {
	if pts <= origin {
		return 1;
	}
	let denom = 1_000_000_000u128 * u128::from(fps.denominator);
	let numerator = (pts - origin) as u128 * u128::from(fps.numerator);
	let due = ((numerator + denom / 2) / denom) as u64;
	if due <= written {
		return 1;
	}
	(due - written + 1).min(STREAM_FILL_MAX)
}

/// The source second the muxed audio must start at for a run whose first
/// encoded frame is `pts`.
///
/// The plan's seek target is only a fallback: a relay that attaches late means
/// the picture starts later than the target, and the sound must follow the
/// picture. A frame within a millisecond of the target keeps the target so a
/// seek's float round-trip cannot move the audio.
fn audio_start_for_first_frame(fallback: f64, pts: i64) -> f64 {
	let first = pts.max(0) as f64 / 1_000_000_000.0;
	if (first - fallback).abs() > 0.001 {
		first
	} else {
		fallback
	}
}

/// The audio half of a live stream.
///
/// The stream encoder always receives pictures on its stdin; when the source
/// file also carries sound, it is muxed in as a second input so the browser's
/// stream is not silent. `start_seconds` is where in `path` this timeline
/// begins: zero for the first play, and the seek target after an in-place seek,
/// so sound and picture resume together.
#[derive(Clone, Debug, PartialEq)]
pub struct StreamAudio {
    /// The source file whose audio stream is muxed alongside the pictures.
    pub path: PathBuf,
    /// Seconds into `path` where this timeline starts.
    pub start_seconds: f64,
    /// An ffmpeg audio filter chain for the muxed sound (Music's equalizer and
    /// normalization). `None` leaves the source sound untouched.
    pub filter: Option<String>,
}

/// The ffmpeg argument list for one live stream, without the program name.
///
/// Pure so a test can pin the contract without spawning a process: raw RGBA on
/// stdin, a 1080p cap on the output, H.264 in fragmented MP4 by default or VP9
/// in WebM. When `audio` is given, the source file is a second input seeked to
/// the timeline start and its first audio stream is muxed in (AAC in fMP4,
/// Opus in WebM); a file with no audio track, or no `audio` at all, stays
/// video-only. The container's media timeline starts at zero; the browser
/// shifts it to the song position with its `SourceBuffer.timestampOffset`.
///
/// This is the software path: it always asks for `libx264`/`libvpx-vp9`. The
/// sink chooses an encoder from [`hwaccel`] and calls
/// [`stream_arguments_with_encoder`]; keeping this entry point means every
/// caller and test that pins the software contract keeps working unchanged.
pub fn stream_arguments(
    format: StreamFormat,
    width: u32,
    height: u32,
    fps: FrameRate,
    audio: Option<&StreamAudio>,
) -> Result<Vec<String>, SinkError> {
    stream_arguments_with_encoder(
        format,
        width,
        height,
        fps,
        audio,
        HwEncoder::Software,
        DEFAULT_STREAM_MAX_HEIGHT,
    )
}

/// The even height the encoder actually sees at one shape and ceiling.
///
/// The scale target and the level/bitrate rule both use this, so a frame is
/// never described at a taller height than it is encoded at.
fn effective_stream_height(height: u32, max_height: u32) -> u32 {
    (height.min(max_height) & !1).max(2)
}

/// True when the live stream must run a `scale` filter.
///
/// A frame already at or below the ceiling with even width and height needs no
/// swscale pass: the encoder accepts it directly. An odd dimension still
/// scales, because yuv420p needs both even, and anything over the ceiling
/// scales down. Skipping the pass is the whole reason to check: a scale on a
/// small preview moves pixels for nothing.
fn stream_needs_scale(width: u32, height: u32, max_height: u32) -> bool {
    height > max_height || width % 2 != 0 || height % 2 != 0
}

/// The scale filter, when [`stream_needs_scale`] says one is needed.
///
/// The target keeps the frame's own height (rounded even to the ceiling)
/// instead of always forcing the ceiling: an odd 719-line preview must not be
/// upscaled to 1080, while a 4K frame over a 2160 plan cap is brought down to
/// 2160.
fn stream_scale_filter(width: u32, height: u32, max_height: u32) -> Option<String> {
    if !stream_needs_scale(width, height, max_height) {
        return None;
    }
    let target = effective_stream_height(height, max_height);
    Some(format!("scale=-2:{target}"))
}

/// The H.264 level and bitrate window an encoder uses at one shape.
///
/// `height` is the effective encoded height, already reduced to the stream
/// ceiling; `fps` above 30 needs the next level up at every tier. The stream
/// was tuned for 720p (level 3.1, 5 Mbit/s) and each tier raises the level and
/// both the cap and its buffer: 1080p, 1440p, 2160p (4K) and above 2160 (8K).
/// The width is part of the signature because level limits also depend on the
/// frame's macroblock count, but today only the height and rate move the
/// answer.
pub(crate) fn h264_level_and_bitrate(
    _width: u32,
    height: u32,
    fps: FrameRate,
) -> (&'static str, &'static str, &'static str) {
    let above_30 = fps.as_f64() > 30.0;
    if height > 2160 {
        if above_30 {
            ("6.2", "120M", "240M")
        } else {
            ("6.0", "80M", "160M")
        }
    } else if height > 1440 {
        if above_30 {
            ("5.2", "40M", "80M")
        } else {
            ("5.1", "30M", "60M")
        }
    } else if height > 1080 {
        if above_30 {
            ("5.1", "30M", "60M")
        } else {
            ("5.0", "20M", "40M")
        }
    } else if height > 720 {
        if above_30 {
            ("4.2", "12M", "24M")
        } else {
            ("4.0", "8M", "16M")
        }
    } else {
        ("3.1", "5M", "10M")
    }
}

/// The codec, filter and rate options an H.264 encoder accepts.
///
/// One builder feeds both the live stream and the [`hwaccel`] one-frame probe,
/// so a probe can only pass when the exact argument list the live stream will
/// use also works. It carries the scale filter (when the shape needs one), the
/// encoder-specific pixel conversion, the codec and its quality/bitrate
/// options, and the `-g`/`-maxrate`/`-bufsize` window every H.264 encoder here
/// accepts. `-keyint_min` and `-sc_threshold` are libx264-only and stay on the
/// software path, because hardware encoders reject options they do not list.
///
/// Muxer options (`-frag_duration`, `-movflags`) are deliberately absent: the
/// probe writes to `-f null`, which has no such options, and they never reach
/// an encoder.
pub(crate) fn h264_encoder_options(
    encoder: HwEncoder,
    width: u32,
    height: u32,
    fps: FrameRate,
    gop: &str,
    max_height: u32,
) -> Vec<String> {
    let strings =
        |parts: &[&str]| -> Vec<String> { parts.iter().map(|part| part.to_string()).collect() };
    let scale = stream_scale_filter(width, height, max_height);
    let effective_height = effective_stream_height(height, max_height);
    let (level, maxrate, bufsize) = h264_level_and_bitrate(width, effective_height, fps);
    let mut options = Vec::new();
    match encoder {
        HwEncoder::Software => {
            if let Some(scale) = &scale {
                options.extend(strings(&["-vf", scale.as_str()]));
            }
            // The software list keeps its own order (and its libx264-only
            // options) so the emitted arguments stay byte-for-byte unchanged.
            options.extend(strings(&[
                "-c:v",
                "libx264",
                "-preset",
                "veryfast",
                "-tune",
                "zerolatency",
                "-profile:v",
                "baseline",
                "-level",
                level,
                "-pix_fmt",
                "yuv420p",
                "-g",
                gop,
                "-keyint_min",
                gop,
                "-sc_threshold",
                "0",
                "-crf",
                "23",
                "-maxrate",
                maxrate,
                "-bufsize",
                bufsize,
            ]));
            return options;
        }
        HwEncoder::Vaapi => {
            // Upload the pictures to the render node; the scale (when needed)
            // runs on the CPU first, then nv12 is uploaded.
            let mut filter = String::new();
            if let Some(scale) = &scale {
                filter.push_str(scale);
                filter.push(',');
            }
            filter.push_str("format=nv12,hwupload");
            options.extend(strings(&[
                "-vaapi_device",
                hwaccel::vaapi_device(),
                "-vf",
                filter.as_str(),
                "-c:v",
                "h264_vaapi",
                "-qp",
                "23",
                // No B-frames: hardware reordering (VA-API measured on Intel
                // HD 530) shifts the video presentation timeline one frame
                // later than the audio muxed from a second input, a 40 ms A/V
                // offset at 25 fps (41.7 ms at 23.976). Software is baseline/
                // zerolatency and never reorders; give hardware the same
                // first-frame contract.
                "-bf",
                "0",
            ]));
        }
        HwEncoder::Qsv => {
            // Quick Sync takes nv12 and does the upload itself; no explicit
            // `-vaapi_device` is passed.
            let mut filter = String::new();
            if let Some(scale) = &scale {
                filter.push_str(scale);
                filter.push(',');
            }
            filter.push_str("format=nv12");
            options.extend(strings(&[
                "-vf",
                filter.as_str(),
                "-c:v",
                "h264_qsv",
                "-preset",
                "veryfast",
                "-global_quality",
                "23",
                "-bf",
                "0",
            ]));
        }
        HwEncoder::Nvenc => {
            // NVENC converts the input itself, so only a needed scale filter is
            // added.
            if let Some(scale) = &scale {
                options.extend(strings(&["-vf", scale.as_str()]));
            }
            options.extend(strings(&[
                "-c:v",
                "h264_nvenc",
                "-preset",
                "p4",
                "-tune",
                "ll",
                "-rc",
                "vbr",
                "-cq",
                "23",
                "-bf",
                "0",
                "-b:v",
                maxrate,
            ]));
        }
    }
    // Every hardware H.264 encoder accepts the GOP and the same rate window the
    // software path computed for this shape; hardware keeps its own profile and
    // level, so neither is forced here.
    options.extend(strings(&[
        "-g", gop, "-maxrate", maxrate, "-bufsize", bufsize,
    ]));
    options
}

/// The MP4 muxer flags that make the live stream fragmented and low-latency.
///
/// Kept apart from [`h264_encoder_options`] because these are output options,
/// not encoder options: the one-frame probe writes to `-f null` and cannot
/// take them.
fn h264_muxer_arguments(fragment: &str) -> Vec<String> {
    [
        "-frag_duration",
        fragment,
        "-movflags",
        "frag_keyframe+empty_moov+default_base_moof",
    ]
    .iter()
    .map(|part| part.to_string())
    .collect()
}

/// The ffmpeg argument list for one live stream with a chosen encoder.
///
/// `encoder` only affects H.264 in fragmented MP4: a WebM stream is always VP9
/// (`libvpx-vp9`), because none of the hardware H.264 encoders can fill a WebM
/// container, so the choice is ignored there. Every H.264 encoder keeps the same
/// GOP, fragment cadence, bitrate cap, 720p cap and frame-rate contract; only
/// the codec flags and the filter chain that feeds it differ. Hardware encoders
/// do not get `-profile:v baseline` because drivers disagree on which profiles
/// they accept.
pub fn stream_arguments_with_encoder(
    format: StreamFormat,
    width: u32,
    height: u32,
    fps: FrameRate,
    audio: Option<&StreamAudio>,
    encoder: HwEncoder,
    max_height: u32,
) -> Result<Vec<String>, SinkError> {
    if width == 0 || height == 0 {
        return Err(SinkError::InvalidFrame(
            "the stream sink needs a non-zero width and height".to_string(),
        ));
    }
    // Software H.264 cannot keep up with 4K/8K in real time. Only the software
    // encoder is refused: a hardware encoder is given the attempt, and its spawn
    // failure becomes the reported error if the driver cannot do that size.
    // The 128x72 probe is far below this gate, so it is unaffected.
    let effective_height = effective_stream_height(height, max_height);
    if effective_height > 1080 && encoder == HwEncoder::Software {
        return Err(SinkError::Record(
            "4K/8K live streaming needs a hardware H.264 encoder; this machine has no \
             working one"
                .to_string(),
        ));
    }
    let size = format!("{width}x{height}");
    let (rate, gop) = stream_rate(fps);
    let gop = gop.to_string();
    let fragment = (STREAM_FRAGMENT_MILLIS * 1000).to_string();
    let scale = stream_scale_filter(width, height, max_height);

    let strings =
        |parts: &[&str]| -> Vec<String> { parts.iter().map(|part| part.to_string()).collect() };
    let mut args = strings(&[
        "-nostdin",
        "-hide_banner",
        "-loglevel",
        "error",
        "-f",
        "rawvideo",
        "-pix_fmt",
        "rgba",
        "-s",
        size.as_str(),
        "-r",
        rate.as_str(),
        "-i",
        "pipe:0",
    ]);

    // With a source to draw sound from, the original file is a second input.
    // A real seek uses an input `-ss` (as the video decoder does); a short head
    // is trimmed after the input instead, because an AVI input seek that small
    // jumps to the next keyframe and starts the sound late. `1:a:0?` maps its
    // first audio stream when it has one and is a no-op when it does not, so a
    // video-only file still produces a valid stream. Without an audio source,
    // `-an` keeps the pictures-only contract.
    let mut audio_trim = None;
    match audio {
        Some(audio) => {
            let start = audio.start_seconds.max(0.0);
            let path = audio.path.to_string_lossy().into_owned();
            if start >= STREAM_AUDIO_SEEK_MIN_SECONDS {
                let start_text = format!("{start}");
                args.extend(strings(&["-ss", start_text.as_str()]));
            } else if start > 0.0 {
                audio_trim = Some(start);
            }
            args.extend(strings(&[
                "-i",
                path.as_str(),
                "-map",
                "0:v:0",
                "-map",
                "1:a:0?",
            ]));
        }
        None => args.push("-an".to_string()),
    }

    // Music's equalizer and normalization ride the muxed sound, so the browser
    // keeps one native element (picture and sound locked) and needs no Web Audio
    // capture. `-af` is an output option, so it follows the maps above. A short
    // start is trimmed here with a sample-accurate `atrim`, never an input seek.
    let trim = audio_trim.map(|start| format!("atrim=start={start},asetpts=PTS-STARTPTS"));
    let filter = match (trim.as_deref(), audio.and_then(|audio| audio.filter.as_deref())) {
        (Some(trim), Some(effects)) => Some(format!("{trim},{effects}")),
        (Some(trim), None) => Some(trim.to_string()),
        (None, Some(effects)) => Some(effects.to_string()),
        (None, None) => None,
    };
    if let Some(filter) = filter {
        args.extend(strings(&["-af", filter.as_str()]));
    }

    // 128 kbit/s is transparent enough for a music stream and small enough not
    // to lift the 5 Mbit/s video cap's tail.
    let audio_codec = |args: &mut Vec<String>, codec: &str| {
        if audio.is_some() {
            args.extend(strings(&["-c:a", codec, "-b:a", "128k"]));
        }
    };

    match format {
        StreamFormat::Fmp4 => {
            // The same builder the encode probe runs, so a probe that passed
            // means this exact option list is what the live stream will send.
            args.extend(h264_encoder_options(
                encoder, width, height, fps, &gop, max_height,
            ));
            // Fragment cadence and muxer flags are output options; the probe
            // writes to `-f null`, so they stay outside the encoder options.
            args.extend(h264_muxer_arguments(&fragment));
            audio_codec(&mut args, "aac");
            args.extend(strings(&["-f", "mp4", "pipe:1"]));
        }
        StreamFormat::Webm => {
            // VP9 only; the encoder choice does not apply to WebM.
            if let Some(scale) = &scale {
                args.extend(strings(&["-vf", scale.as_str()]));
            }
            args.extend(strings(&[
                "-c:v",
                "libvpx-vp9",
                "-deadline",
                "realtime",
                "-cpu-used",
                "5",
                "-b:v",
                "0",
                "-crf",
                "32",
                "-g",
                gop.as_str(),
            ]));
            audio_codec(&mut args, "libopus");
            args.extend(strings(&["-f", "webm", "pipe:1"]));
        }
    }
    Ok(args)
}

/// One ffmpeg process turning raw RGBA into a live fMP4 or WebM stream.
///
/// The reader thread forwards stdout in bounded chunks; the sink drains them on
/// each frame and writes to the browser's socket. A full channel backpressures
/// ffmpeg, so memory stays bounded without dropping encoded bytes.
struct StreamEncoder {
    child: Child,
    stdin: Option<BufWriter<std::process::ChildStdin>>,
    chunks: Option<Receiver<Vec<u8>>>,
    reader: Option<JoinHandle<()>>,
    width: u32,
    height: u32,
    /// The encoder this process was spawned with, so a mid-stream write failure
    /// can be attributed to hardware (and latched to software) or software.
    encoder: HwEncoder,
}

impl StreamEncoder {
    fn spawn(
        format: StreamFormat,
        width: u32,
        height: u32,
        fps: FrameRate,
        audio: Option<&StreamAudio>,
        encoder: HwEncoder,
        max_height: u32,
    ) -> Result<Self, SinkError> {
        let arguments =
            stream_arguments_with_encoder(format, width, height, fps, audio, encoder, max_height)?;
        let mut child = Command::new("ffmpeg")
            .args(&arguments)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|error| {
                SinkError::Record(format!("could not start ffmpeg for the stream: {error}"))
            })?;
        let Some(stdin) = child.stdin.take() else {
            let _ = child.kill();
            let _ = child.wait();
            return Err(SinkError::Record(
                "ffmpeg did not provide a stdin pipe for the stream".to_string(),
            ));
        };
        let Some(stdout) = child.stdout.take() else {
            let _ = child.kill();
            let _ = child.wait();
            return Err(SinkError::Record(
                "ffmpeg did not provide a stdout pipe for the stream".to_string(),
            ));
        };
        let (sender, chunks) = sync_channel(16);
        let reader = std::thread::spawn(move || read_stream_chunks(stdout, sender));
        Ok(Self {
            child,
            stdin: Some(BufWriter::with_capacity(RECORD_BUFFER_BYTES, stdin)),
            chunks: Some(chunks),
            reader: Some(reader),
            width,
            height,
            encoder,
        })
    }

    /// Pack only the visible row bytes and hand ffmpeg one whole frame.
    fn write(&mut self, frame: &Frame) -> Result<(), SinkError> {
        let row_bytes = self.width as usize * BYTES_PER_PIXEL;
        let stdin = self.stdin.as_mut().ok_or(SinkError::AlreadyFinished)?;
        for y in 0..self.height {
            stdin
                .write_all(&frame.row(y)[..row_bytes])
                .map_err(|error| {
                    SinkError::Record(format!(
                        "could not write frame to the stream encoder: {error}"
                    ))
                })?;
        }
        stdin.flush().map_err(|error| {
            SinkError::Record(format!(
                "could not flush frame to the stream encoder: {error}"
            ))
        })
    }

    /// Every encoded chunk ready since the last drain.
    fn drain(&self) -> Vec<Vec<u8>> {
        match self.chunks.as_ref() {
            Some(chunks) => chunks.try_iter().collect(),
            None => Vec::new(),
        }
    }

    /// Close stdin, kill and reap ffmpeg, and wait for the reader.
    fn finish(&mut self) {
        self.stdin = None;
        let _ = self.child.kill();
        let _ = self.child.wait();
        // Dropping the receiver unblocks a reader waiting to send.
        self.chunks = None;
        if let Some(reader) = self.reader.take() {
            let _ = reader.join();
        }
    }
}

impl Drop for StreamEncoder {
    fn drop(&mut self) {
        // A dropped sink must never leave ffmpeg behind.
        self.finish();
    }
}

/// Read ffmpeg's stdout in chunks and hand each to the sink over a bounded
/// channel. A closed receiver ends the thread.
///
/// The copy out of the stack buffer is the channel's ownership transfer:
/// filling a `Vec` with `read_to_end` instead would not send until the chunk
/// filled or the pipe closed, delaying every small fragment behind a full
/// buffer, so each available read is forwarded at once.
fn read_stream_chunks(mut stdout: impl Read, sender: SyncSender<Vec<u8>>) {
    let mut buffer = [0u8; STREAM_CHUNK_BYTES];
    loop {
        match stdout.read(&mut buffer) {
            Ok(0) => break,
            Ok(read) => {
                if sender.send(buffer[..read].to_vec()).is_err() {
                    break;
                }
            }
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        }
    }
}

/// A live H.264 fMP4 (or VP9 WebM) stream to one browser over loopback.
///
/// The sink binds `127.0.0.1`, reports its port before any encoder exists, and
/// accepts one client at a time. The manager connects to the port and relays
/// the bytes; ffmpeg is spawned lazily on the first frame written *after* a
/// client attaches, so an idle sink costs no process. A client that disconnects
/// or falls too far behind is dropped (with its encoder) and the next frame may
/// accept a fresh one; a stream fault never stops the frame graph.
///
/// An in-place seek is not a disconnect: [`Sink::discontinuity`] keeps the
/// client and the bound listener and drops only the encoder, so the next frame
/// spawns a fresh ffmpeg whose `ftyp`+`moov` starts a new timeline at PTS 0 on
/// the same loopback connection.
pub struct StreamSink {
    listener: TcpListener,
    client: Option<BroadcastClient>,
    format: StreamFormat,
    width: u32,
    height: u32,
    /// The plan-driven height ceiling; frames above it are scaled down.
    max_height: u32,
    fps: FrameRate,
    /// The source file whose audio is muxed into the stream, if any.
    audio: Option<PathBuf>,
    /// An ffmpeg audio filter chain applied to the muxed source sound, so the
    /// browser path keeps one native element and needs no Web Audio capture.
    audio_filter: Option<String>,
    /// Where in `audio` this timeline starts; the seek target after a jump.
    audio_start_seconds: f64,
    /// The first frame's PTS in this stream's timeline. The encoder count is
    /// derived from the elapsed PTS so a dropped frame does not shorten the
    /// picture.
    timeline_origin: Option<i64>,
    /// Encoder frames written since the timeline began.
    timeline_written: u64,
    encoder: Option<StreamEncoder>,
    finished: bool,
}

impl StreamSink {
    /// Bind `127.0.0.1:port` for a program of the given shape; port `0` asks
    /// the OS for a free one.
    ///
    /// `audio` is the source file whose sound should travel with the pictures;
    /// `None` (a synthetic or video-only source) keeps the stream silent.
    ///
    /// `max_height` is the stream ceiling: the plan's `max_height` when it has
    /// one, else [`DEFAULT_STREAM_MAX_HEIGHT`]. A frame at or below it keeps its
    /// own height; a taller one is scaled down to it.
    pub fn bind(
        port: u16,
        format: StreamFormat,
        width: u32,
        height: u32,
        fps: FrameRate,
        audio: Option<PathBuf>,
        max_height: u32,
    ) -> Result<Self, SinkError> {
        if width == 0 || height == 0 {
            return Err(SinkError::InvalidFrame(
                "the stream sink needs a non-zero width and height".to_string(),
            ));
        }
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, port))
            .map_err(|error| SinkError::Io(format!("bind stream on 127.0.0.1:{port}: {error}")))?;
        listener
            .set_nonblocking(true)
            .map_err(|error| SinkError::Io(format!("stream listener: {error}")))?;
        Ok(Self {
            listener,
            client: None,
            format,
            width,
            height,
            max_height,
            fps,
            audio,
            audio_filter: None,
            audio_start_seconds: 0.0,
            timeline_origin: None,
            timeline_written: 0,
            encoder: None,
            finished: false,
        })
    }

    /// The address a browser or the manager should connect to.
    pub fn local_addr(&self) -> Result<SocketAddr, SinkError> {
        self.listener
            .local_addr()
            .map_err(|error| SinkError::Io(format!("stream address: {error}")))
    }

    /// The bound loopback port, available before the encoder exists.
    pub fn port(&self) -> Result<u16, SinkError> {
        self.local_addr().map(|address| address.port())
    }

    /// The container this sink publishes.
    pub fn format(&self) -> StreamFormat {
        self.format
    }

    /// Attach the ffmpeg audio filter chain for the muxed source sound.
    pub(crate) fn set_audio_filter(&mut self, filter: Option<String>) {
        self.audio_filter = filter;
    }

    /// True while a client is attached.
    pub fn has_client(&self) -> bool {
        self.client.is_some()
    }

    /// Accept one waiting client, if any. Returns whether one is attached.
    ///
    /// The listener is non-blocking, so a caller may poll this. [`Sink::write`]
    /// calls it once per frame. At most one client is attached at a time.
    pub fn accept_client(&mut self) -> bool {
        if self.client.is_some() {
            return true;
        }
        match self.listener.accept() {
            Ok((stream, _)) => {
                let _ = stream.set_nodelay(true);
                let _ = stream.set_nonblocking(true);
                self.client = Some(BroadcastClient::new(stream));
                true
            }
            Err(_) => false,
        }
    }

    /// Drop the viewer and its encoder together: bytes mid-container are useless
    /// to a new client, so a reconnect starts a fresh stream.
    fn drop_client(&mut self) {
        self.client = None;
        self.encoder = None;
        self.timeline_origin = None;
        self.timeline_written = 0;
    }

    /// Spawn one encoder for the current shape and audio position.
    ///
    /// The audio input's `-ss` is read here, so a seek target recorded by
    /// [`Sink::discontinuity`] is what the next encoder seeks the source's
    /// sound to.
    fn spawn_encoder(&self) -> Result<StreamEncoder, SinkError> {
        let audio = self.audio.as_ref().map(|path| StreamAudio {
            path: path.clone(),
            start_seconds: self.audio_start_seconds,
            filter: self.audio_filter.clone(),
        });
        // Detection is cached process-wide, so the capability probe runs at
        // most once — on this first spawn — and a seek or reconnect reuses it.
        // A mid-stream hardware failure sets a latch that `selected_encoder`
        // consults on every call, so the next spawn here chooses software.
        let encoder = hwaccel::selected_encoder();
        match StreamEncoder::spawn(
            self.format,
            self.width,
            self.height,
            self.fps,
            audio.as_ref(),
            encoder,
            self.max_height,
        ) {
            Ok(spawned) => Ok(spawned),
            Err(error) => {
                // A hardware encoder that cannot even start is a runtime
                // failure the one-frame probe missed; latch software for later
                // spawns.
                if encoder.is_hardware() {
                    hwaccel::note_hardware_failure();
                }
                Err(error)
            }
        }
    }

    /// Keep the viewer and the bound listener, replace only the encoder.
    ///
    /// An in-place seek restarts the media timeline at zero. The old encoder
    /// died with its container and its bytes belong to the previous timeline,
    /// so they are discarded rather than written ahead of the new `ftyp`: both
    /// the encoder's undrained chunks and any bytes still queued for the
    /// socket. The replacement encoder is spawned here, eagerly, so ffmpeg's
    /// startup runs while the engine is still decoding to the seek target
    /// instead of after the first post-seek frame. It stays idle until that
    /// frame arrives, and is owned by this sink: it is killed by the next
    /// discontinuity, by `drop_client`, or by `finish`, so a spawn that never
    /// sees a frame dies with the client rather than leaking.
    fn keep_client_drop_encoder(&mut self) {
        self.encoder = None;
        self.timeline_origin = None;
        self.timeline_written = 0;
        if let Some(client) = self.client.as_mut() {
            client.pending.clear();
            client.offset = 0;
        }
        // A broken ffmpeg is a stream fault, not a graph fault: leave the
        // encoder absent and let the next write retry (and drop the client if
        // it still fails), exactly as the lazy path did.
        if self.width != 0 && self.height != 0 {
            if let Ok(encoder) = self.spawn_encoder() {
                self.encoder = Some(encoder);
            }
        }
    }

    /// Move whatever ffmpeg has produced to the client's socket.
    fn drain_to_client(&mut self) {
        let chunks = match self.encoder.as_ref() {
            Some(encoder) => encoder.drain(),
            None => return,
        };
        if chunks.is_empty() {
            return;
        }
        let (failed, behind) = match self.client.as_mut() {
            Some(client) => {
                if client.pending.is_empty() && client.offset == 0 {
                    // The caught-up common case: adopt the first chunk's
                    // allocation as the pending buffer instead of copying it
                    // in, then append the rest by slice.
                    let mut chunks = chunks.into_iter();
                    client.pending = chunks.next().unwrap_or_default();
                    for chunk in chunks {
                        client.pending.extend_from_slice(&chunk);
                    }
                } else {
                    for chunk in &chunks {
                        client.pending.extend_from_slice(chunk);
                    }
                }
                let failed = client.write_pending().is_err();
                // A live stream may run for a whole film; do not retain the
                // bytes already handed to the socket.
                client.compact();
                (failed, client.queued() > STREAM_MAX_PENDING_BYTES)
            }
            None => return,
        };
        if failed || behind {
            self.drop_client();
        }
    }
}

impl Sink for StreamSink {
    fn name(&self) -> &'static str {
        "stream"
    }

    fn write(&mut self, frame: &Frame) -> Result<(), SinkError> {
        if self.finished {
            return Err(SinkError::AlreadyFinished);
        }
        self.accept_client();
        if self.client.is_none() {
            // No browser yet: ffmpeg is neither spawned nor fed.
            return Ok(());
        }
        if frame.width() != self.width || frame.height() != self.height {
            // A switched program changed shape; a mid-stream format change is
            // not readable, so a reconnect starts a clean stream.
            self.drop_client();
            self.width = frame.width();
            self.height = frame.height();
            return Ok(());
        }
        if self.width == 0 || self.height == 0 {
            self.drop_client();
            return Ok(());
        }
        if self.encoder.is_none() {
            // The first frame this sink encodes is the start of this picture.
            // The plan's seek target can be older by however long the relay
            // took to attach (the worker paces on while nobody listens), so
            // muxing the audio from that stale target would run the sound
            // ahead of the picture.
            self.audio_start_seconds =
                audio_start_for_first_frame(self.audio_start_seconds, frame.pts());
            match self.spawn_encoder() {
                Ok(encoder) => self.encoder = Some(encoder),
                // A missing or broken ffmpeg is a stream fault, not a graph fault.
                Err(_) => {
                    self.drop_client();
                    return Ok(());
                }
            }
        }
        // The encoder timestamps rawvideo by frame count. In master-clock mode
        // the worker drops frames to keep up with the sound; repeating the
        // frame for each skipped slot keeps the picture on the source clock
        // instead of shortening it into a growing A/V drift.
        let origin = match self.timeline_origin {
            Some(origin) => origin,
            None => {
                let origin = frame.pts();
                self.timeline_origin = Some(origin);
                origin
            }
        };
        let fill = stream_fill(origin, frame.pts(), self.fps, self.timeline_written);
        let mut wrote = 0u64;
        let mut was_hardware = false;
        let mut write_failed = false;
        for _ in 0..fill {
            match self.encoder.as_mut() {
                Some(encoder) => {
                    was_hardware = encoder.encoder.is_hardware();
                    if encoder.write(frame).is_err() {
                        write_failed = true;
                        break;
                    }
                    wrote += 1;
                }
                None => break,
            }
        }
        self.timeline_written = self.timeline_written.saturating_add(wrote);
        if write_failed {
            if was_hardware {
                // The hardware encoder's write pipe broke after the probe
                // passed. Latch software so the next spawn (a reconnect or a
                // seek) is safe. This run still drops the viewer on purpose: a
                // mid-stream swap would splice a second `ftyp`/`moov` into a
                // MediaSource that already accepted the first, and MSE rejects
                // a second initialization segment on the same SourceBuffer.
                hwaccel::note_hardware_failure();
            }
            self.drop_client();
            return Ok(());
        }
        self.drain_to_client();
        Ok(())
    }

    fn discontinuity(&mut self, start_seconds: f64) {
        // A seek moves the program in place; the browser resets its MSE and
        // the fresh fragment arrives on the same loopback socket. The fresh
        // encoder seeks the source's audio to the same place the picture
        // resumes, so sound and video restart together rather than back at 0.
        self.audio_start_seconds = start_seconds.max(0.0);
        if self.client.is_some() {
            self.keep_client_drop_encoder();
        }
    }

    fn finish(&mut self) -> Result<(), SinkError> {
        self.finished = true;
        self.drop_client();
        Ok(())
    }
}

/// The default quality for a recording; ffmpeg's CRF scale is 0 (lossless
/// enough to be huge) to 51 (small and rough).
pub const DEFAULT_RECORD_CRF: u8 = 30;

/// The highest CRF the encoders accept.
pub const MAX_RECORD_CRF: u8 = 51;

/// Bytes buffered between a frame and ffmpeg's stdin.
const RECORD_BUFFER_BYTES: usize = 1 << 20;

/// Which encoder a recording path selects.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RecordCodec {
    /// WebM with `libvpx-vp9`, for `.webm`.
    Vp9,
    /// MP4 or MOV with `libx264`, for `.mp4` and `.mov`.
    H264,
}

/// The encoder a path names, or why the path cannot be recorded.
///
/// A recording is only ever written to an absolute path with a known
/// container, so the manager and the engine agree on the file the manager
/// reserved before the first frame.
pub fn record_codec_for_path(path: &Path) -> Result<RecordCodec, SinkError> {
    if !path.is_absolute() {
        return Err(SinkError::Record(format!(
            "path {} must be absolute",
            path.display()
        )));
    }
    let extension = path
        .extension()
        .and_then(|extension| extension.to_str())
        .map(str::to_ascii_lowercase);
    match extension.as_deref() {
        Some("webm") => Ok(RecordCodec::Vp9),
        Some("mp4") | Some("mov") => Ok(RecordCodec::H264),
        Some(other) => Err(SinkError::Record(format!(
            "path {} has extension {other:?}; use .webm, .mp4 or .mov",
            path.display()
        ))),
        None => Err(SinkError::Record(format!(
            "path {} needs a .webm, .mp4 or .mov extension",
            path.display()
        ))),
    }
}

/// Everything the encoder needs that a [`Frame`] does not carry.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RecordConfig {
    /// The absolute output path, already reserved by the manager.
    pub path: PathBuf,
    /// Constant-rate factor, 0..=[`MAX_RECORD_CRF`].
    pub crf: u8,
    /// Output width in pixels.
    pub width: u32,
    /// Output height in pixels.
    pub height: u32,
    /// The rate the raw frames arrive at.
    pub fps: FrameRate,
}

/// The ffmpeg argument list for one recording, without the program name.
///
/// This is pure so a test can pin the contract without spawning a process:
/// raw RGBA on stdin, the rows already tightly packed, a scale step that
/// rounds an odd output down to an even one (yuv420p requires it), then the
/// encoder selected by the path's extension.
pub fn record_arguments(config: &RecordConfig) -> Result<Vec<String>, SinkError> {
    let codec = record_codec_for_path(&config.path)?;
    if config.crf > MAX_RECORD_CRF {
        return Err(SinkError::Record(format!(
            "crf {} is above the maximum {MAX_RECORD_CRF}",
            config.crf
        )));
    }
    if config.width == 0 || config.height == 0 {
        return Err(SinkError::Record(
            "a recording needs a non-zero width and height".to_string(),
        ));
    }

    let size = format!("{}x{}", config.width, config.height);
    let rate = format!("{}/{}", config.fps.numerator, config.fps.denominator);
    let crf = config.crf.to_string();
    let path = config.path.to_string_lossy().into_owned();

    let mut args: Vec<String> = [
        "-hide_banner",
        "-loglevel",
        "error",
        "-y",
        "-f",
        "rawvideo",
        "-pixel_format",
        "rgba",
        "-video_size",
        &size,
        "-framerate",
        &rate,
        "-i",
        "-",
        "-an",
        "-vf",
        "scale=trunc(iw/2)*2:trunc(ih/2)*2",
    ]
    .iter()
    .map(|argument| argument.to_string())
    .collect();

    match codec {
        RecordCodec::Vp9 => {
            args.extend(
                [
                    "-c:v",
                    "libvpx-vp9",
                    "-crf",
                    &crf,
                    "-b:v",
                    "0",
                    "-deadline",
                    "realtime",
                    "-cpu-used",
                    "8",
                    "-pix_fmt",
                    "yuv420p",
                    &path,
                ]
                .iter()
                .map(|argument| argument.to_string()),
            );
        }
        RecordCodec::H264 => {
            args.extend(
                [
                    "-c:v",
                    "libx264",
                    "-preset",
                    "veryfast",
                    "-crf",
                    &crf,
                    "-pix_fmt",
                    "yuv420p",
                    "-movflags",
                    "+faststart",
                    &path,
                ]
                .iter()
                .map(|argument| argument.to_string()),
            );
        }
    }
    Ok(args)
}

/// A recording of the final program frames, written by a child ffmpeg.
///
/// The sink owns ffmpeg's stdin and writes only the visible bytes of each row:
/// raw RGB(A) has no stride padding, so a frame with padded rows is packed on
/// the way out. [`finish`](RecordSink::finish) closes stdin and waits for the
/// encoder; a nonzero exit is reported as an error, and a second call is a
/// no-op that repeats the stored verdict.
pub struct RecordSink {
    child: Child,
    stdin: Option<BufWriter<std::process::ChildStdin>>,
    path: PathBuf,
    width: u32,
    height: u32,
    frames: u64,
    finished: bool,
    exit_error: Option<String>,
}

impl RecordSink {
    /// Spawn ffmpeg and keep its stdin. The output path is created by ffmpeg.
    pub fn spawn(config: &RecordConfig) -> Result<Self, SinkError> {
        let arguments = record_arguments(config)?;
        let mut child = Command::new("ffmpeg")
            .args(&arguments)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            // A pipe here would fill and block the encoder if nobody read it.
            // The exit status is the failure the status line reports.
            .stderr(Stdio::null())
            .spawn()
            .map_err(|error| {
                SinkError::Record(format!(
                    "could not start ffmpeg for {}: {error}",
                    config.path.display()
                ))
            })?;
        let Some(stdin) = child.stdin.take() else {
            let _ = child.kill();
            let _ = child.wait();
            return Err(SinkError::Record(
                "ffmpeg did not provide a stdin pipe".to_string(),
            ));
        };
        Ok(Self {
            child,
            stdin: Some(BufWriter::with_capacity(RECORD_BUFFER_BYTES, stdin)),
            path: config.path.clone(),
            width: config.width,
            height: config.height,
            frames: 0,
            finished: false,
            exit_error: None,
        })
    }

    /// The file being written.
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Frames accepted by ffmpeg so far.
    pub fn frames(&self) -> u64 {
        self.frames
    }

    /// The recorded width.
    pub fn width(&self) -> u32 {
        self.width
    }

    /// The recorded height.
    pub fn height(&self) -> u32 {
        self.height
    }
}

impl Sink for RecordSink {
    fn name(&self) -> &'static str {
        "record"
    }

    fn write(&mut self, frame: &Frame) -> Result<(), SinkError> {
        if self.finished {
            return Err(SinkError::AlreadyFinished);
        }
        if frame.width() != self.width || frame.height() != self.height {
            return Err(SinkError::Record(format!(
                "frame is {}x{}, recording expects {}x{}",
                frame.width(),
                frame.height(),
                self.width,
                self.height
            )));
        }
        match frame.format() {
            PixelFormat::Rgba8 => {}
        }

        let row_bytes = self.width as usize * BYTES_PER_PIXEL;
        let stdin = self.stdin.as_mut().ok_or(SinkError::AlreadyFinished)?;
        for y in 0..self.height {
            // `row` includes any stride padding; ffmpeg gets only the pixels.
            stdin
                .write_all(&frame.row(y)[..row_bytes])
                .map_err(|error| {
                    SinkError::Record(format!(
                        "could not write frame to ffmpeg for {}: {error}",
                        self.path.display()
                    ))
                })?;
        }
        stdin.flush().map_err(|error| {
            SinkError::Record(format!(
                "could not flush frame to ffmpeg for {}: {error}",
                self.path.display()
            ))
        })?;
        self.frames += 1;
        Ok(())
    }

    fn finish(&mut self) -> Result<(), SinkError> {
        if self.finished {
            return match &self.exit_error {
                Some(message) => Err(SinkError::Record(message.clone())),
                None => Ok(()),
            };
        }
        self.finished = true;
        // Closing stdin is what tells ffmpeg the stream ended.
        self.stdin = None;
        match self.child.wait() {
            Ok(status) if status.success() => Ok(()),
            Ok(status) => {
                let message = format!(
                    "ffmpeg exited with {status} writing {}",
                    self.path.display()
                );
                self.exit_error = Some(message.clone());
                Err(SinkError::Record(message))
            }
            Err(error) => {
                let message = format!(
                    "could not wait for ffmpeg writing {}: {error}",
                    self.path.display()
                );
                self.exit_error = Some(message.clone());
                Err(SinkError::Record(message))
            }
        }
    }
}

impl Drop for RecordSink {
    fn drop(&mut self) {
        // A recorder dropped on an error path must not leave ffmpeg behind.
        let _ = self.finish();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Instant, SystemTime, UNIX_EPOCH};

    fn temp_dir(tag: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("the clock is after the epoch")
            .as_nanos();
        let dir =
            std::env::temp_dir().join(format!("jawn-video-{tag}-{}-{nanos}", std::process::id()));
        fs::create_dir_all(&dir).expect("create the test directory");
        dir
    }

    fn sample_frame() -> Frame {
        let mut frame = Frame::new(3, 2, 0);
        frame.set_pixel(0, 0, [255, 0, 0, 255]);
        frame.set_pixel(1, 0, [0, 255, 0, 255]);
        frame.set_pixel(2, 0, [0, 0, 255, 255]);
        frame.set_pixel(0, 1, [10, 20, 30, 40]);
        frame.set_pixel(1, 1, [50, 60, 70, 80]);
        frame.set_pixel(2, 1, [90, 100, 110, 120]);
        frame
    }

    #[test]
    fn a_png_starts_with_the_signature_and_a_correct_ihdr() {
        let png = encode_png(&sample_frame()).expect("encode");
        assert_eq!(&png[..8], &PNG_SIGNATURE);

        assert_eq!(&png[8..12], &13u32.to_be_bytes());
        assert_eq!(&png[12..16], b"IHDR");
        assert_eq!(u32::from_be_bytes(png[16..20].try_into().unwrap()), 3);
        assert_eq!(u32::from_be_bytes(png[20..24].try_into().unwrap()), 2);
        assert_eq!(png[24], 8, "bit depth");
        assert_eq!(png[25], 6, "RGBA colour type");
        assert_eq!(png[26], 0, "deflate");
        assert_eq!(png[27], 0, "adaptive filters");
        assert_eq!(png[28], 0, "no interlace");

        let stored_crc = u32::from_be_bytes(png[29..33].try_into().unwrap());
        assert_eq!(stored_crc, !crc32_update(0xFFFF_FFFF, &png[12..29]));
    }

    #[test]
    fn the_idat_is_a_stored_zlib_stream_with_an_adler_trailer() {
        let png = encode_png(&sample_frame()).expect("encode");
        // IHDR ends at byte 33; IDAT's length, type and data follow.
        let idat_len = u32::from_be_bytes(png[33..37].try_into().unwrap()) as usize;
        assert_eq!(&png[37..41], b"IDAT");
        let idat = &png[41..41 + idat_len];

        assert_eq!(&idat[..2], &[0x78, 0x01], "zlib header");
        assert_eq!(idat[2] & 1, 1, "one final stored block");
        // Three RGBA pixels plus one filter byte per row, two rows.
        let raw_len = (3 * BYTES_PER_PIXEL + 1) * 2;
        assert_eq!(
            u16::from_le_bytes([idat[3], idat[4]]) as usize,
            raw_len,
            "stored block LEN"
        );
        assert_eq!(
            u16::from_le_bytes([idat[5], idat[6]]) as usize,
            !raw_len & 0xFFFF,
            "stored block NLEN"
        );

        let mut raw = Vec::new();
        for y in 0..2 {
            raw.push(0);
            raw.extend_from_slice(&sample_frame().row(y)[..12]);
        }
        assert_eq!(
            u32::from_be_bytes(idat[idat_len - 4..].try_into().unwrap()),
            adler32(&raw),
            "adler trailer"
        );
    }

    #[test]
    fn a_png_ends_with_iend() {
        let png = encode_png(&sample_frame()).expect("encode");
        assert_eq!(
            &png[png.len() - 12..],
            &[0, 0, 0, 0, b'I', b'E', b'N', b'D', 0xAE, 0x42, 0x60, 0x82]
        );
    }

    #[test]
    fn an_empty_picture_is_rejected() {
        assert_eq!(
            encode_png(&Frame::new(0, 0, 0)),
            Err(SinkError::InvalidFrame(
                "PNG needs a non-zero width and height".to_string()
            ))
        );
    }

    #[test]
    fn the_file_sink_writes_a_real_png_and_finishes_once() {
        let dir = temp_dir("sink");
        let mut sink = PngFileSink::new(&dir, "frame");
        assert_eq!(sink.name(), "png-file");
        assert_eq!(sink.next_path(), dir.join("frame_000000.png"));

        sink.write(&sample_frame()).expect("write");
        assert_eq!(sink.written(), 1);
        let path = sink.path_for(0);
        let bytes = fs::read(&path).expect("read the written file");
        assert_eq!(&bytes[..8], &PNG_SIGNATURE);
        assert_eq!(&bytes[12..16], b"IHDR");

        sink.finish().expect("finish");
        assert_eq!(sink.write(&sample_frame()), Err(SinkError::AlreadyFinished));

        fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn frame_paths_are_sequential() {
        let sink = PngFileSink::new("/tmp/jawn-video-paths", "shot");
        assert_eq!(
            sink.path_for(0),
            Path::new("/tmp/jawn-video-paths/shot_000000.png")
        );
        assert_eq!(
            sink.path_for(41),
            Path::new("/tmp/jawn-video-paths/shot_000041.png")
        );
    }

    #[test]
    fn a_preview_header_round_trips_and_rejects_a_bad_magic() {
        let header = PreviewHeader {
            width: 1280,
            height: 720,
            stride: 5120,
            sequence: 7,
            pts: 1_000_000,
        };
        let bytes = header.to_bytes();
        assert_eq!(PreviewHeader::from_bytes(&bytes), Ok(header));
        assert_eq!(header.frame_len(), Some(5120 * 720));

        let mut bad = bytes;
        bad[0] = b'X';
        assert!(PreviewHeader::from_bytes(&bad).is_err());
    }

    #[test]
    fn the_preview_sink_streams_a_framed_frame_over_loopback() {
        use std::io::Read;
        use std::time::Duration;

        let mut sink = PreviewSink::bind_loopback().expect("bind a preview");
        let addr = sink.local_addr().expect("the bound address");
        let mut client = TcpStream::connect(addr).expect("connect to the preview");
        client.set_read_timeout(Some(Duration::from_secs(2))).ok();

        let mut attached = false;
        for _ in 0..200 {
            if sink.accept_client().expect("accept the client") {
                attached = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(attached, "the loopback client attached");

        let frame = sample_frame();
        sink.write(&frame).expect("write a frame");
        assert_eq!(sink.sequence(), 1);

        let mut header = [0u8; PREVIEW_HEADER_LEN];
        client.read_exact(&mut header).expect("read the header");
        let header = PreviewHeader::from_bytes(&header).expect("parse the header");
        assert_eq!(header.width, 3);
        assert_eq!(header.height, 2);
        assert_eq!(header.stride, 12);
        assert_eq!(header.sequence, 0);
        assert_eq!(header.pts, 0);

        let mut data = vec![0u8; header.frame_len().expect("a bounded frame")];
        client.read_exact(&mut data).expect("read the pixels");
        assert_eq!(&data, frame.data());
    }

    #[test]
    fn a_preview_write_with_no_client_is_a_no_op() {
        let mut sink = PreviewSink::bind_loopback().expect("bind a preview");
        sink.write(&sample_frame())
            .expect("no client is not an error");
        assert_eq!(sink.sequence(), 0);
        assert!(!sink.has_client());
    }

    #[test]
    fn the_broadcast_sink_fans_the_same_frame_out_to_two_clients() {
        use std::io::Read;
        use std::time::Duration;

        let mut sink = BroadcastSink::bind_loopback().expect("bind a broadcast");
        let addr = sink.local_addr().expect("the bound address");
        let mut first = TcpStream::connect(addr).expect("connect the first viewer");
        let mut second = TcpStream::connect(addr).expect("connect the second viewer");
        first.set_read_timeout(Some(Duration::from_secs(2))).ok();
        second.set_read_timeout(Some(Duration::from_secs(2))).ok();

        let mut attached = false;
        for _ in 0..200 {
            sink.accept_clients().expect("accept the viewers");
            if sink.client_count() == 2 {
                attached = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(attached, "both loopback viewers attached");

        let frame = sample_frame();
        sink.write(&frame).expect("write a frame");
        assert_eq!(sink.sequence(), 1);

        for (label, client) in [("first", &mut first), ("second", &mut second)] {
            let mut header = [0u8; PREVIEW_HEADER_LEN];
            client
                .read_exact(&mut header)
                .unwrap_or_else(|error| panic!("{label} header: {error}"));
            let header = PreviewHeader::from_bytes(&header).expect("parse the header");
            assert_eq!(header.width, 3, "{label} width");
            assert_eq!(header.height, 2, "{label} height");
            assert_eq!(header.stride, 12, "{label} stride");
            assert_eq!(header.sequence, 0, "{label} sequence");
            assert_eq!(header.pts, 0, "{label} pts");
            let mut data = vec![0u8; header.frame_len().expect("a bounded frame")];
            client
                .read_exact(&mut data)
                .unwrap_or_else(|error| panic!("{label} pixels: {error}"));
            assert_eq!(&data, frame.data(), "{label} received the same pixels");
        }
    }

    #[test]
    fn a_dropped_broadcast_viewer_does_not_stop_the_other() {
        use std::io::Read;
        use std::net::Shutdown;
        use std::time::Duration;

        let mut sink = BroadcastSink::bind_loopback().expect("bind a broadcast");
        let addr = sink.local_addr().expect("the bound address");
        let leaving = TcpStream::connect(addr).expect("connect the viewer that leaves");
        let mut staying = TcpStream::connect(addr).expect("connect the viewer that stays");
        staying.set_read_timeout(Some(Duration::from_secs(2))).ok();

        for _ in 0..200 {
            sink.accept_clients().expect("accept the viewers");
            if sink.client_count() == 2 {
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        assert_eq!(sink.client_count(), 2, "both viewers attached");

        let frame = sample_frame();
        sink.write(&frame).expect("write the first frame");
        // Shut the leaving viewer before the next frame, so the writer meets the
        // break instead of a buffered success on a leaked handle.
        leaving.shutdown(Shutdown::Both).ok();
        drop(leaving);

        let read_frame = |client: &mut TcpStream| {
            let mut header = [0u8; PREVIEW_HEADER_LEN];
            client.read_exact(&mut header).expect("a header");
            let header = PreviewHeader::from_bytes(&header).expect("parse the header");
            let mut data = vec![0u8; header.frame_len().expect("a bounded frame")];
            client.read_exact(&mut data).expect("the pixels");
            (header, data)
        };

        // The first write after the shutdown may still fit the socket buffer;
        // keep writing until the dead viewer is released, reading the live one
        // every time so it never stalls.
        let mut frames = 0;
        for _ in 0..64 {
            sink.write(&frame).expect("write to the remaining viewer");
            let (header, data) = read_frame(&mut staying);
            assert_eq!(&data, frame.data(), "the staying viewer keeps receiving");
            assert_eq!(header.width, 3);
            frames += 1;
            if sink.client_count() == 1 {
                break;
            }
        }
        assert_eq!(sink.client_count(), 1, "the dropped viewer was released");
        assert!(frames >= 1, "the other viewer kept receiving");

        sink.finish().expect("finish");
        assert_eq!(sink.client_count(), 0, "finish closes every viewer");
    }

    #[test]
    fn the_broadcast_quality_tiers_pin_q_and_scale() {
        let cases = [
            ("high", 5u32, 720u32, "scale=trunc(iw/2)*2:trunc(ih/2)*2"),
            ("medium", 10, 720, "scale=trunc(iw/2)*2:trunc(ih/2)*2"),
            ("low", 12, 480, "scale=-2:480"),
            ("lowest", 15, 360, "scale=-2:360"),
        ];
        for (name, q, height, scale) in cases {
            let profile = BroadcastProfile::from_name(name).unwrap_or_else(|| panic!("{name}"));
            assert_eq!(profile.q, q, "{name} q");
            assert_eq!(profile.height, height, "{name} height");
            assert_eq!(profile.name(), name, "{name} name");
            let arguments = mjpeg_arguments(1280, 720, profile);
            let q_index = arguments
                .iter()
                .position(|argument| argument == "-q:v")
                .expect("a -q:v flag");
            assert_eq!(arguments[q_index + 1], q.to_string(), "{name} -q:v");
            let vf_index = arguments
                .iter()
                .position(|argument| argument == "-vf")
                .expect("a -vf flag");
            assert_eq!(arguments[vf_index + 1], scale, "{name} scale");
        }
        assert_eq!(BroadcastProfile::from_name("ultra"), None);
        assert_eq!(
            BroadcastProfile::default(),
            BroadcastProfile::from_name("high").expect("high")
        );
    }

    #[test]
    fn a_tall_quality_cap_never_upscales() {
        let profile = BroadcastProfile::from_name("low").expect("low");
        assert_eq!(
            profile.scale_filter(360),
            "scale=trunc(iw/2)*2:trunc(ih/2)*2",
            "a source shorter than the cap is not upscaled"
        );
        assert_eq!(profile.scale_filter(1080), "scale=-2:480");
    }

    #[test]
    fn an_in_place_profile_keeps_the_port_and_the_viewers() {
        let mut sink = BroadcastSink::bind_loopback_with_format(BroadcastFormat::Mjpeg)
            .expect("bind an MJPEG broadcast");
        let addr = sink.local_addr().expect("the bound address");
        let _client = TcpStream::connect(addr).expect("connect the viewer");
        for _ in 0..200 {
            sink.accept_clients().expect("accept the viewer");
            if sink.client_count() == 1 {
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        assert_eq!(sink.client_count(), 1, "the viewer attached");
        assert_eq!(sink.profile(), BroadcastProfile::default());

        assert!(
            sink.set_broadcast_profile(BroadcastProfile::from_name("low").expect("low")),
            "a broadcast accepts a new profile"
        );
        assert_eq!(
            sink.profile(),
            BroadcastProfile::from_name("low").expect("low")
        );
        assert_eq!(
            sink.local_addr().expect("the bound address"),
            addr,
            "the bound port is unchanged"
        );
        assert_eq!(sink.client_count(), 1, "the viewer is unchanged");
        sink.finish().expect("finish");
    }

    #[test]
    fn a_broadcast_format_round_trips_through_its_wire_name() {
        assert_eq!(
            BroadcastFormat::from_wire("jvid"),
            Some(BroadcastFormat::Jvid)
        );
        assert_eq!(
            BroadcastFormat::from_wire("mjpeg"),
            Some(BroadcastFormat::Mjpeg)
        );
        assert_eq!(BroadcastFormat::from_wire("mpeg"), None);
        assert_eq!(BroadcastFormat::from_wire("JVID"), None);
        assert_eq!(BroadcastFormat::Jvid.as_str(), "jvid");
        assert_eq!(BroadcastFormat::Mjpeg.as_str(), "mjpeg");
    }

    /// A reader that hands out at most `step` bytes per read, so marker pairs
    /// straddle read boundaries exactly as a pipe read can split them.
    struct ChunkReader {
        data: Vec<u8>,
        pos: usize,
        step: usize,
    }

    impl std::io::Read for ChunkReader {
        fn read(&mut self, out: &mut [u8]) -> std::io::Result<usize> {
            let remaining = &self.data[self.pos..];
            let count = remaining.len().min(self.step).min(out.len());
            out[..count].copy_from_slice(&remaining[..count]);
            self.pos += count;
            Ok(count)
        }
    }

    fn read_jpegs(data: Vec<u8>, step: usize) -> Vec<Vec<u8>> {
        let (sender, receiver) = std::sync::mpsc::sync_channel(8);
        let reader = ChunkReader { data, pos: 0, step };
        let handle = std::thread::spawn(move || read_mjpeg_stream(reader, sender));
        let jpegs: Vec<Vec<u8>> = receiver.iter().collect();
        handle.join().expect("the MJPEG reader thread");
        jpegs
    }

    #[test]
    fn the_mjpeg_reader_frames_jpegs_at_every_chunk_split() {
        // Garbage (ending in a lone FF), two JPEGs — the first carrying a
        // lone FF 00 inside — and a trailing incomplete JPEG that must not
        // be emitted.
        let mut stream = vec![0x41, 0x42, 0xFF];
        let mut first = vec![0xFF, 0xD8, 0x11, 0xFF, 0x00, 0x22];
        first.extend_from_slice(&[0xFF, 0xD9]);
        let mut second = vec![0xFF, 0xD8, 0x33];
        second.extend_from_slice(&[0xFF, 0xD9]);
        stream.extend_from_slice(&first);
        stream.extend_from_slice(&second);
        stream.extend_from_slice(&[0xFF, 0xD8, 0x44]);

        // Every split point, including FF|D9 for an EOI and FF|D8 for an SOI.
        for step in 1..=9 {
            assert_eq!(
                read_jpegs(stream.clone(), step),
                vec![first.clone(), second.clone()],
                "step {step}"
            );
        }
    }

    #[test]
    fn the_mjpeg_reader_resumes_its_eoi_search_in_a_large_jpeg() {
        let mut jpeg = vec![0xFF, 0xD8];
        jpeg.extend_from_slice(&vec![0x11u8; 100_000]);
        jpeg.extend_from_slice(&[0xFF, 0xD9]);
        for step in [7, 1024, 16 * 1024] {
            assert_eq!(
                read_jpegs(jpeg.clone(), step),
                vec![jpeg.clone()],
                "step {step}"
            );
        }
    }

    /// A 16x16 frame with a little structure, big enough to survive the MJPEG
    /// scaler (3x2, the sample frame, is too small).
    fn mjpeg_sample_frame(pts: i64) -> Frame {
        let mut frame = Frame::new(16, 16, pts);
        for y in 0..16 {
            for x in 0..16 {
                frame.set_pixel(x, y, [(x * 16) as u8, (y * 16) as u8, 128, 255]);
            }
        }
        frame
    }

    /// The index of the first FF D9 at or after the MVID header.
    fn first_eoi(bytes: &[u8]) -> Option<usize> {
        bytes
            .windows(2)
            .enumerate()
            .skip(MJPEG_HEADER_LEN)
            .find(|(_, pair)| pair == &[0xFF, 0xD9])
            .map(|(index, _)| index)
    }

    #[test]
    fn the_mjpeg_broadcast_sink_sends_divm_framed_jpegs() {
        use std::io::Read;
        use std::time::{Duration, Instant};

        let mut sink = BroadcastSink::bind_loopback_with_format(BroadcastFormat::Mjpeg)
            .expect("bind an MJPEG broadcast");
        assert_eq!(sink.format(), BroadcastFormat::Mjpeg);
        let addr = sink.local_addr().expect("the bound address");
        let mut client = TcpStream::connect(addr).expect("connect the viewer");
        client
            .set_read_timeout(Some(Duration::from_millis(250)))
            .ok();

        let mut attached = false;
        for _ in 0..200 {
            sink.accept_clients().expect("accept the viewer");
            if sink.client_count() == 1 {
                attached = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(attached, "the loopback viewer attached");

        // ffmpeg encodes asynchronously, so feed a frame and poll for its JPEG.
        // One write can hand ffmpeg the pixels before it has produced the image;
        // the next write drains the channel.
        let frame = mjpeg_sample_frame(500_000_000);
        let deadline = Instant::now() + Duration::from_secs(5);
        let mut received: Vec<u8> = Vec::new();
        while Instant::now() < deadline && first_eoi(&received).is_none() {
            match sink.write(&frame) {
                Ok(()) => {}
                Err(SinkError::Record(message)) => {
                    eprintln!("skipping the MJPEG broadcast test: {message}");
                    return;
                }
                Err(error) => panic!("write an MJPEG frame: {error}"),
            }
            let mut chunk = [0u8; 64 * 1024];
            match client.read(&mut chunk) {
                Ok(0) => panic!("the viewer socket closed"),
                Ok(read) => received.extend_from_slice(&chunk[..read]),
                Err(error)
                    if error.kind() == std::io::ErrorKind::WouldBlock
                        || error.kind() == std::io::ErrorKind::TimedOut => {}
                Err(error) => panic!("read an MJPEG frame: {error}"),
            }
        }

        let end = first_eoi(&received).expect("a complete JPEG within five seconds");
        assert!(received.len() >= MJPEG_HEADER_LEN + 2, "a whole MVID frame");
        assert_eq!(&received[0..4], b"DIVM");
        assert_eq!(
            u32::from_le_bytes(received[0..4].try_into().unwrap()),
            0x4D56_4944
        );
        let media = f64::from_le_bytes(received[4..12].try_into().unwrap());
        assert!(media.is_finite() && media >= 0.0, "media time {media}");
        assert_eq!(
            u32::from_le_bytes(received[12..16].try_into().unwrap()),
            0,
            "the first MVID frame carries sequence 0"
        );
        assert_eq!(
            &received[16..18],
            &[0xFF, 0xD8],
            "the payload is a JPEG SOI"
        );
        assert_eq!(
            &received[end..end + 2],
            &[0xFF, 0xD9],
            "the JPEG ends at EOI"
        );

        sink.finish().expect("finish");
    }

    fn record_config(path: &str) -> RecordConfig {
        RecordConfig {
            path: PathBuf::from(path),
            crf: DEFAULT_RECORD_CRF,
            width: 64,
            height: 48,
            fps: FrameRate::hz(30),
        }
    }

    #[test]
    fn a_webm_recording_uses_libvpx_vp9() {
        let arguments = record_arguments(&record_config("/tmp/out.webm")).expect("arguments");
        assert_eq!(
            arguments,
            vec![
                "-hide_banner",
                "-loglevel",
                "error",
                "-y",
                "-f",
                "rawvideo",
                "-pixel_format",
                "rgba",
                "-video_size",
                "64x48",
                "-framerate",
                "30/1",
                "-i",
                "-",
                "-an",
                "-vf",
                "scale=trunc(iw/2)*2:trunc(ih/2)*2",
                "-c:v",
                "libvpx-vp9",
                "-crf",
                "30",
                "-b:v",
                "0",
                "-deadline",
                "realtime",
                "-cpu-used",
                "8",
                "-pix_fmt",
                "yuv420p",
                "/tmp/out.webm",
            ]
        );
    }

    #[test]
    fn mp4_and_mov_recordings_use_libx264() {
        for path in ["/tmp/out.mp4", "/tmp/out.mov"] {
            let mut config = record_config(path);
            config.crf = 24;
            let arguments = record_arguments(&config).expect("arguments");
            let codec = arguments
                .iter()
                .position(|argument| argument == "-c:v")
                .expect("a codec flag");
            assert_eq!(arguments[codec + 1], "libx264");
            assert!(arguments.contains(&"-preset".to_string()));
            assert!(arguments.contains(&"veryfast".to_string()));
            assert!(arguments.contains(&"-movflags".to_string()));
            assert!(arguments.contains(&"+faststart".to_string()));
            assert_eq!(arguments.last().map(String::as_str), Some(path));
            let crf = arguments
                .iter()
                .position(|argument| argument == "-crf")
                .expect("a crf flag");
            assert_eq!(arguments[crf + 1], "24");
        }
    }

    #[test]
    fn a_recording_path_neglects_a_bad_extension_or_relative_form() {
        assert_eq!(
            record_codec_for_path(Path::new("/tmp/out.webm")),
            Ok(RecordCodec::Vp9)
        );
        assert_eq!(
            record_codec_for_path(Path::new("/tmp/out.MP4")),
            Ok(RecordCodec::H264)
        );
        assert!(record_codec_for_path(Path::new("out.webm")).is_err());
        assert!(record_codec_for_path(Path::new("/tmp/out.mkv")).is_err());
        assert!(record_codec_for_path(Path::new("/tmp/out")).is_err());
    }

    #[test]
    fn a_recording_rejects_an_out_of_range_crf_and_zero_dimensions() {
        let mut config = record_config("/tmp/out.webm");
        config.crf = MAX_RECORD_CRF + 1;
        assert!(record_arguments(&config).is_err());

        let mut config = record_config("/tmp/out.webm");
        config.width = 0;
        assert!(record_arguments(&config).is_err());
    }

    #[test]
    fn a_recording_packs_padded_rows_and_finishes_once() {
        // A 3-pixel wide frame with a stride of 16 bytes: four bytes of
        // padding per row must not reach ffmpeg.
        let dir = temp_dir("record-pack");
        let path = dir.join("packed.webm");
        let config = RecordConfig {
            path: path.clone(),
            crf: DEFAULT_RECORD_CRF,
            width: 3,
            height: 2,
            fps: FrameRate::hz(30),
        };
        let mut data = vec![0u8; 16 * 2];
        for y in 0..2 {
            for x in 0..3 {
                let start = y * 16 + x * BYTES_PER_PIXEL;
                data[start..start + BYTES_PER_PIXEL].copy_from_slice(&[
                    x as u8 * 40,
                    y as u8 * 60,
                    90,
                    255,
                ]);
            }
        }
        let padded = Frame::from_rgba(3, 2, 16, 0, data).expect("a padded frame");
        assert_eq!(padded.stride(), 16);

        let mut sink = RecordSink::spawn(&config).expect("spawn ffmpeg");
        assert_eq!(sink.name(), "record");
        assert_eq!(sink.path(), path.as_path());
        assert_eq!(sink.frames(), 0);
        sink.write(&padded).expect("write one frame");
        assert_eq!(sink.frames(), 1);
        sink.finish().expect("finish");
        assert_eq!(sink.write(&padded), Err(SinkError::AlreadyFinished));
        assert_eq!(sink.finish(), Ok(()), "finish is idempotent");
        let metadata = fs::metadata(&path).expect("the encoded file exists");
        assert!(metadata.len() > 0, "ffmpeg wrote bytes");
        fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn a_real_webm_encodes_and_is_not_empty() {
        let available = Command::new("ffmpeg")
            .arg("-version")
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map(|status| status.success())
            .unwrap_or(false);
        if !available {
            eprintln!("skipping: ffmpeg is not installed");
            return;
        }

        let dir = temp_dir("record-encode");
        let path = dir.join("two-frames.webm");
        let config = RecordConfig {
            path: path.clone(),
            crf: DEFAULT_RECORD_CRF,
            width: 64,
            height: 48,
            fps: FrameRate::hz(30),
        };
        let mut sink = RecordSink::spawn(&config).expect("spawn ffmpeg");
        for frame_index in 0..2u8 {
            let mut frame = Frame::new(64, 48, 0);
            for y in 0..48 {
                for x in 0..64 {
                    frame.set_pixel(x, y, [frame_index * 100, x as u8, y as u8, 255]);
                }
            }
            sink.write(&frame).expect("write a frame");
        }
        sink.finish().expect("ffmpeg encodes two frames");
        let metadata = fs::metadata(&path).expect("the encoded file exists");
        assert!(metadata.len() > 0, "the webm is not empty");
        fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn a_stream_format_round_trips_and_defaults_to_fmp4() {
        assert_eq!(StreamFormat::default(), StreamFormat::Fmp4);
        assert_eq!(StreamFormat::from_wire("fmp4"), Some(StreamFormat::Fmp4));
        assert_eq!(StreamFormat::from_wire("webm"), Some(StreamFormat::Webm));
        assert_eq!(StreamFormat::from_wire("mkv"), None);
        assert_eq!(StreamFormat::from_wire("FMP4"), None);
        assert_eq!(StreamFormat::Fmp4.as_str(), "fmp4");
        assert_eq!(StreamFormat::Webm.as_str(), "webm");
    }

    #[test]
    fn stream_arguments_select_h264_fmp4_and_vp9_webm() {
        let fmp4 = stream_arguments(StreamFormat::Fmp4, 1280, 720, FrameRate::hz(30), None)
            .expect("fmp4 arguments");
        let codec = fmp4
            .iter()
            .position(|argument| argument == "-c:v")
            .expect("a codec flag");
        assert_eq!(fmp4[codec + 1], "libx264");
        assert!(fmp4.contains(&"-tune".to_string()));
        assert!(fmp4.contains(&"zerolatency".to_string()));
        assert!(fmp4.contains(&"frag_keyframe+empty_moov+default_base_moof".to_string()));
        assert_eq!(fmp4[fmp4.len() - 3..].to_vec(), vec!["-f", "mp4", "pipe:1"]);
        let gop = fmp4
            .iter()
            .position(|argument| argument == "-g")
            .expect("a GOP flag");
        assert_eq!(fmp4[gop + 1], "8", "a quarter second at 30 fps");
        let fragment = fmp4
            .iter()
            .position(|argument| argument == "-frag_duration")
            .expect("a fragment duration flag");
        assert_eq!(
            fmp4[fragment + 1],
            "50000",
            "the first fragment waits at most 50 ms (microseconds)"
        );
        assert_eq!(fmp4[fmp4.len() - 1], "pipe:1");
        // No audio source: the pictures-only contract is unchanged.
        assert!(
            fmp4.contains(&"-an".to_string()),
            "no audio input disables sound"
        );
        assert!(!fmp4.contains(&"-c:a".to_string()));
        assert!(!fmp4.contains(&"-map".to_string()));

        let webm = stream_arguments(
            StreamFormat::Webm,
            320,
            240,
            FrameRate::new(30_000, 1001),
            None,
        )
        .expect("webm arguments");
        let codec = webm
            .iter()
            .position(|argument| argument == "-c:v")
            .expect("a codec flag");
        assert_eq!(webm[codec + 1], "libvpx-vp9");
        assert_eq!(
            webm[webm.len() - 3..].to_vec(),
            vec!["-f", "webm", "pipe:1"]
        );
        let gop = webm
            .iter()
            .position(|argument| argument == "-g")
            .expect("a GOP flag");
        assert_eq!(webm[gop + 1], "7", "a quarter second at 29.97 fps");
        assert!(
            !webm.contains(&"-frag_duration".to_string()),
            "the WebM muxer has no fragment-duration flag"
        );
    }

    #[test]
    fn software_h264_level_and_bitrate_follow_the_output_shape() {
        // 720p keeps the contract the stream shipped with; a taller picture
        // raises the level and the bitrate cap, and every tier above 30 fps
        // needs the next level up to hold its macroblock rate.
        let cases = [
            (1280, 720, FrameRate::hz(30), "3.1", "5M", "10M"),
            (1920, 1080, FrameRate::hz(30), "4.0", "8M", "16M"),
            (1920, 1080, FrameRate::hz(60), "4.2", "12M", "24M"),
        ];
        for (width, height, fps, level, maxrate, bufsize) in cases {
            let args = stream_arguments(StreamFormat::Fmp4, width, height, fps, None)
                .expect("fmp4 arguments");
            let value = |flag: &str| {
                let at = args
                    .iter()
                    .position(|argument| argument == flag)
                    .unwrap_or_else(|| panic!("no {flag} for {width}x{height}@{fps:?}"));
                args[at + 1].as_str()
            };
            assert_eq!(value("-level"), level, "level for {width}x{height}@{fps:?}");
            assert_eq!(
                value("-maxrate"),
                maxrate,
                "maxrate for {width}x{height}@{fps:?}"
            );
            assert_eq!(
                value("-bufsize"),
                bufsize,
                "bufsize for {width}x{height}@{fps:?}"
            );
            assert_eq!(value("-profile:v"), "baseline", "baseline at every size");
        }

        // The pure helper is the rule, not a copy of it: 29.97 fps stays at
        // 4.0 because it is at or under 30, and a small frame stays at 3.1
        // whatever the rate.
        assert_eq!(
            h264_level_and_bitrate(1920, 1080, FrameRate::new(30_000, 1001)),
            ("4.0", "8M", "16M")
        );
        assert_eq!(
            h264_level_and_bitrate(640, 360, FrameRate::hz(60)),
            ("3.1", "5M", "10M")
        );

        // The high tiers, which the software encoder cannot reach live but
        // which the same rule sizes for a hardware encoder.
        let high = [
            (1440, 30, "5.0", "20M", "40M"),
            (1440, 60, "5.1", "30M", "60M"),
            (2160, 30, "5.1", "30M", "60M"),
            (2160, 60, "5.2", "40M", "80M"),
            (4320, 30, "6.0", "80M", "160M"),
            (4320, 60, "6.2", "120M", "240M"),
        ];
        for (height, rate, level, maxrate, bufsize) in high {
            assert_eq!(
                h264_level_and_bitrate(0, height, FrameRate::hz(rate)),
                (level, maxrate, bufsize),
                "{height}p at {rate} fps"
            );
        }
    }

    #[test]
    fn a_4k_software_stream_is_refused_but_hardware_is_allowed() {
        let fps = FrameRate::hz(30);
        let refused = stream_arguments_with_encoder(
            StreamFormat::Fmp4,
            3840,
            2160,
            fps,
            None,
            HwEncoder::Software,
            2160,
        )
        .expect_err("software cannot stream 4K live");
        assert!(
            refused.to_string().contains("hardware H.264 encoder"),
            "the refusal names the hardware need: {refused}"
        );

        // The same shape is allowed for each hardware encoder; whether the
        // driver can do it is a spawn failure, not an argument refusal.
        for encoder in [HwEncoder::Vaapi, HwEncoder::Qsv, HwEncoder::Nvenc] {
            let args = stream_arguments_with_encoder(
                StreamFormat::Fmp4,
                3840,
                2160,
                fps,
                None,
                encoder,
                2160,
            )
            .unwrap_or_else(|error| panic!("{encoder:?} refused 4K: {error}"));
            assert!(args.contains(&"-maxrate".to_string()));
        }

        // Below the gate the software encoder is still allowed (720p/1080p).
        stream_arguments_with_encoder(
            StreamFormat::Fmp4,
            1920,
            1080,
            fps,
            None,
            HwEncoder::Software,
            1080,
        )
        .expect("1080p still runs on software");
    }

    #[test]
    fn the_plan_ceiling_controls_the_stream_scale_target() {
        let fps = FrameRate::hz(30);
        let scale = |width: u32, height: u32, ceiling: u32| -> Option<String> {
            let args = stream_arguments_with_encoder(
                StreamFormat::Fmp4,
                width,
                height,
                fps,
                None,
                HwEncoder::Nvenc,
                ceiling,
            )
            .expect("hardware arguments");
            args.iter()
                .position(|arg| arg == "-vf")
                .map(|at| args[at + 1].clone())
        };

        // 4K at its own ceiling is encoded as-is.
        assert_eq!(scale(3840, 2160, 2160), None);
        // 8K over a 2160 plan cap is brought down to 2160.
        assert_eq!(scale(7680, 4320, 2160), Some("scale=-2:2160".to_string()));
        // 8K with a 4320 plan cap is not scaled at all.
        assert_eq!(scale(7680, 4320, 4320), None);
    }

    #[test]
    fn the_stream_sink_stores_its_plan_ceiling() {
        let high = StreamSink::bind(
            0,
            StreamFormat::Fmp4,
            3840,
            2160,
            FrameRate::hz(30),
            None,
            2160,
        )
        .expect("bind a 4K stream");
        assert_eq!(high.max_height, 2160, "a 4K plan is not scaled to 1080");

        let default = StreamSink::bind(
            0,
            StreamFormat::Fmp4,
            64,
            48,
            FrameRate::hz(30),
            None,
            DEFAULT_STREAM_MAX_HEIGHT,
        )
        .expect("bind the default stream");
        assert_eq!(
            default.max_height, 1080,
            "no plan cap keeps the 1080 ceiling"
        );
    }

    #[test]
    fn stream_arguments_cap_the_gop_near_a_quarter_second() {
        // The fragment cadence is the encoder's only contribution to the
        // Music MSE overlay's latency, so it is pinned per frame rate. The
        // bitrate cap stays in force: the extra keyframes may not lift the
        // stream past the 6 Mbit/s gate.
        let cases = [
            (FrameRate::hz(1), "1"),
            (FrameRate::hz(24), "6"),
            (FrameRate::hz(25), "6"),
            (FrameRate::hz(30), "8"),
            (FrameRate::new(30_000, 1001), "7"),
            (FrameRate::hz(60), "15"),
        ];
        for (fps, want) in cases {
            let args =
                stream_arguments(StreamFormat::Fmp4, 640, 360, fps, None).expect("fmp4 arguments");
            let gop = args.iter().position(|a| a == "-g").expect("a -g flag");
            assert_eq!(args[gop + 1], want, "-g for {fps:?}");
            let min = args
                .iter()
                .position(|a| a == "-keyint_min")
                .expect("a -keyint_min flag");
            assert_eq!(args[min + 1], want, "-keyint_min for {fps:?}");
            assert!(args.contains(&"-maxrate".to_string()), "the cap survives");
            assert!(args.contains(&"5M".to_string()), "the cap is 5 Mbit/s");
            assert!(args.contains(&"-sc_threshold".to_string()));
            assert!(args.contains(&"0".to_string()));
        }
    }

    #[test]
    fn a_frame_at_or_below_the_cap_with_even_sides_is_not_rescaled() {
        // 720p and smaller even frames are encoded as-is; an odd side or a
        // frame over the cap still gets the scale filter, because yuv420p
        // needs even sides and the cap must be enforced.
        let small = stream_arguments(StreamFormat::Fmp4, 640, 360, FrameRate::hz(30), None)
            .expect("small fmp4 arguments");
        assert!(
            !small.contains(&"-vf".to_string()),
            "no swscale below the cap: {small:?}"
        );

        let at_cap = stream_arguments(StreamFormat::Fmp4, 1280, 720, FrameRate::hz(30), None)
            .expect("720p arguments");
        assert!(
            !at_cap.contains(&"-vf".to_string()),
            "720p needs no rescale"
        );

        let odd = stream_arguments(StreamFormat::Fmp4, 641, 360, FrameRate::hz(30), None)
            .expect("odd arguments");
        let filter = odd.iter().position(|a| a == "-vf").expect("a scale filter");
        assert_eq!(
            odd[filter + 1],
            "scale=-2:360",
            "an odd width keeps its height"
        );

        let tall = stream_arguments(StreamFormat::Fmp4, 1280, 1080, FrameRate::hz(30), None)
            .expect("tall arguments");
        assert!(
            !tall.contains(&"-vf".to_string()),
            "1080p is the ceiling and needs no rescale"
        );

        let huge = stream_arguments(StreamFormat::Fmp4, 3840, 2160, FrameRate::hz(30), None)
            .expect("huge arguments");
        let filter = huge
            .iter()
            .position(|a| a == "-vf")
            .expect("a scale filter");
        assert_eq!(huge[filter + 1], "scale=-2:1080", "4K is capped to 1080");
    }

    #[test]
    fn hardware_encoders_swap_the_codec_and_keep_the_container_contract() {
        let fps = FrameRate::hz(30);
        let software = stream_arguments(StreamFormat::Fmp4, 1280, 1080, fps, None)
            .expect("software arguments");
        assert!(software.contains(&"libx264".to_string()));
        assert!(
            software.contains(&"baseline".to_string()),
            "software keeps baseline"
        );
        assert!(software.contains(&"-sc_threshold".to_string()));

        // VA-API: upload to the render node, encode with h264_vaapi at -qp 23.
        let vaapi = stream_arguments_with_encoder(
            StreamFormat::Fmp4,
            1280,
            1080,
            fps,
            None,
            HwEncoder::Vaapi,
            DEFAULT_STREAM_MAX_HEIGHT,
        )
        .expect("vaapi arguments");
        let device = vaapi
            .iter()
            .position(|a| a == "-vaapi_device")
            .expect("a device flag");
        assert_eq!(vaapi[device + 1], "/dev/dri/renderD128");
        let filter = vaapi
            .iter()
            .position(|a| a == "-vf")
            .expect("a filter flag");
        assert_eq!(
            vaapi[filter + 1],
            "format=nv12,hwupload",
            "1080p is under the ceiling, so only the format upload runs"
        );
        assert!(vaapi.contains(&"h264_vaapi".to_string()));
        let qp = vaapi.iter().position(|a| a == "-qp").expect("a qp flag");
        assert_eq!(vaapi[qp + 1], "23");
        assert!(
            !vaapi.contains(&"baseline".to_string()),
            "no forced profile on hardware"
        );
        assert!(
            !vaapi.contains(&"-sc_threshold".to_string()),
            "libx264-only option is omitted"
        );

        // QSV: nv12 in, h264_qsv with global quality 23.
        let qsv = stream_arguments_with_encoder(
            StreamFormat::Fmp4,
            640,
            360,
            fps,
            None,
            HwEncoder::Qsv,
            DEFAULT_STREAM_MAX_HEIGHT,
        )
        .expect("qsv arguments");
        let filter = qsv.iter().position(|a| a == "-vf").expect("a filter flag");
        assert_eq!(qsv[filter + 1], "format=nv12", "no scale below the cap");
        assert!(qsv.contains(&"h264_qsv".to_string()));
        let quality = qsv
            .iter()
            .position(|a| a == "-global_quality")
            .expect("a quality flag");
        assert_eq!(qsv[quality + 1], "23");

        // NVENC: p4/ll/vbr/cq 23 with a 5 Mbit/s target and no filter at 720p.
        let nvenc = stream_arguments_with_encoder(
            StreamFormat::Fmp4,
            1280,
            720,
            fps,
            None,
            HwEncoder::Nvenc,
            DEFAULT_STREAM_MAX_HEIGHT,
        )
        .expect("nvenc arguments");
        assert!(nvenc.contains(&"h264_nvenc".to_string()));
        assert!(
            !nvenc.contains(&"-vf".to_string()),
            "NVENC converts on its own at 720p"
        );
        let preset = nvenc
            .iter()
            .position(|a| a == "-preset")
            .expect("a preset flag");
        assert_eq!(nvenc[preset + 1], "p4");
        let tune = nvenc
            .iter()
            .position(|a| a == "-tune")
            .expect("a tune flag");
        assert_eq!(nvenc[tune + 1], "ll");
        let rc = nvenc.iter().position(|a| a == "-rc").expect("an rc flag");
        assert_eq!(nvenc[rc + 1], "vbr");
        let cq = nvenc.iter().position(|a| a == "-cq").expect("a cq flag");
        assert_eq!(nvenc[cq + 1], "23");

        // Every hardware encoder keeps the GOP, the shape's rate cap and the
        // fragment cadence. 1080p now caps at 8 Mbit/s; 720p and below keep 5.
        for (args, maxrate) in [(&vaapi, "8M"), (&qsv, "5M"), (&nvenc, "5M")] {
            assert!(args.contains(&"-g".to_string()));
            assert!(args.contains(&"-maxrate".to_string()));
            assert!(
                args.contains(&maxrate.to_string()),
                "expected a {maxrate} cap in {args:?}"
            );
            assert!(args.contains(&"-bufsize".to_string()));
            assert!(args.contains(&"-frag_duration".to_string()));
            assert!(args.contains(&"frag_keyframe+empty_moov+default_base_moof".to_string()));
            assert_eq!(args[args.len() - 3..].to_vec(), vec!["-f", "mp4", "pipe:1"]);
        }
        // NVENC's target bitrate follows the same cap, not a hardcoded 5M.
        let nvenc_rate = nvenc.iter().position(|a| a == "-b:v").expect("a b:v flag");
        assert_eq!(nvenc[nvenc_rate + 1], "5M", "720p nvenc target");
    }

    #[test]
    fn hardware_encoders_disable_b_frames_for_audio_sync() {
        let fps = FrameRate::hz(25);
        for encoder in [HwEncoder::Vaapi, HwEncoder::Qsv, HwEncoder::Nvenc] {
            let args = stream_arguments_with_encoder(
                StreamFormat::Fmp4,
                640,
                360,
                fps,
                None,
                encoder,
                DEFAULT_STREAM_MAX_HEIGHT,
            )
            .expect("hardware arguments");
            let bf = args
                .iter()
                .position(|a| a == "-bf")
                .unwrap_or_else(|| panic!("{encoder:?} has no -bf: {args:?}"));
            assert_eq!(
                args[bf + 1],
                "0",
                "{encoder:?} must not reorder: a B-frame delays video one frame \
                 behind the audio muxed beside it"
            );
        }
    }

    #[test]
    fn a_webm_stream_stays_vp9_whatever_the_encoder_choice() {
        let args = stream_arguments_with_encoder(
            StreamFormat::Webm,
            640,
            360,
            FrameRate::hz(30),
            None,
            HwEncoder::Vaapi,
            DEFAULT_STREAM_MAX_HEIGHT,
        )
        .expect("webm arguments");
        assert!(args.contains(&"libvpx-vp9".to_string()));
        assert!(!args.contains(&"h264_vaapi".to_string()));
        assert_eq!(
            args[args.len() - 3..].to_vec(),
            vec!["-f", "webm", "pipe:1"]
        );
    }

    #[test]
    fn the_stream_sink_reports_its_port_before_a_client() {
        let sink = StreamSink::bind(
            0,
            StreamFormat::Fmp4,
            64,
            48,
            FrameRate::hz(30),
            None,
            DEFAULT_STREAM_MAX_HEIGHT,
        )
        .expect("bind the stream sink");
        assert_eq!(sink.format(), StreamFormat::Fmp4);
        assert!(!sink.has_client());
        assert!(sink.port().expect("the bound port") > 0);
        assert!(StreamSink::bind(
            0,
            StreamFormat::Fmp4,
            0,
            48,
            FrameRate::hz(30),
            None,
            DEFAULT_STREAM_MAX_HEIGHT
        )
        .is_err());
    }

    #[test]
    fn the_stream_sink_sends_a_fragmented_mp4() {
        use std::io::Read;
        use std::time::Instant;

        let available = Command::new("ffmpeg")
            .arg("-version")
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map(|status| status.success())
            .unwrap_or(false);
        if !available {
            eprintln!("skipping: ffmpeg is not installed");
            return;
        }

        let mut sink = StreamSink::bind(
            0,
            StreamFormat::Fmp4,
            64,
            48,
            FrameRate::hz(30),
            None,
            DEFAULT_STREAM_MAX_HEIGHT,
        )
        .expect("bind the stream sink");
        let addr = sink.local_addr().expect("the bound address");
        let mut client = TcpStream::connect(addr).expect("connect the browser");
        client
            .set_read_timeout(Some(Duration::from_millis(250)))
            .ok();

        let mut attached = false;
        for _ in 0..200 {
            if sink.accept_client() {
                attached = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(attached, "the loopback client attached");

        // Build one frame once; ffmpeg takes its rate from the arguments, not
        // each frame's pts.
        let mut frame = Frame::new(64, 48, 0);
        for y in 0..48u32 {
            for x in 0..64u32 {
                frame.set_pixel(x, y, [(x * 4) as u8, (y * 5) as u8, 128, 255]);
            }
        }

        let deadline = Instant::now() + Duration::from_secs(10);
        let mut received: Vec<u8> = Vec::new();
        let has_box = |bytes: &[u8], name: &[u8; 4]| bytes.windows(4).any(|kind| kind == name);
        while Instant::now() < deadline
            && !(has_box(&received, b"ftyp") && has_box(&received, b"moof"))
        {
            match sink.write(&frame) {
                Ok(()) => {}
                Err(error) => panic!("write a stream frame: {error}"),
            }
            let mut chunk = [0u8; 64 * 1024];
            match client.read(&mut chunk) {
                Ok(0) => break,
                Ok(read) => received.extend_from_slice(&chunk[..read]),
                Err(error)
                    if error.kind() == std::io::ErrorKind::WouldBlock
                        || error.kind() == std::io::ErrorKind::TimedOut => {}
                Err(error) => panic!("read the stream: {error}"),
            }
            std::thread::sleep(Duration::from_millis(5));
        }

        assert!(
            received.windows(4).any(|box_type| box_type == b"ftyp"),
            "expected an ftyp box, got {} byte(s)",
            received.len()
        );
        assert!(
            received.windows(4).any(|box_type| box_type == b"moof"),
            "expected a moof fragment, got {} byte(s)",
            received.len()
        );
        sink.finish().expect("finish");
    }

    // ---- the stream sink's discontinuity state machine ---------------------

    fn ffmpeg_available() -> bool {
        Command::new("ffmpeg")
            .arg("-version")
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map(|status| status.success())
            .unwrap_or(false)
    }

    fn stream_test_frame(width: u32, height: u32, tint: u8) -> Frame {
        let mut frame = Frame::new(width, height, 0);
        for y in 0..height {
            for x in 0..width {
                frame.set_pixel(x, y, [(x * 3) as u8, (y * 5) as u8, tint, 255]);
            }
        }
        frame
    }

    /// Attach one loopback client, polling the non-blocking listener.
    fn attach_stream_client(sink: &mut StreamSink) -> TcpStream {
        let addr = sink.local_addr().expect("the bound address");
        let client = TcpStream::connect(addr).expect("connect the browser");
        client
            .set_read_timeout(Some(Duration::from_millis(250)))
            .ok();
        for _ in 0..200 {
            if sink.accept_client() {
                return client;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        panic!("the loopback client attached");
    }

    /// Drain whatever the non-blocking socket has, up to the read timeout.
    fn read_available(client: &mut TcpStream, into: &mut Vec<u8>) {
        use std::io::Read;
        let mut chunk = [0u8; 64 * 1024];
        loop {
            match client.read(&mut chunk) {
                Ok(0) => break,
                Ok(read) => into.extend_from_slice(&chunk[..read]),
                Err(error)
                    if error.kind() == std::io::ErrorKind::WouldBlock
                        || error.kind() == std::io::ErrorKind::TimedOut =>
                {
                    break
                }
                Err(_) => break,
            }
        }
    }

    /// Write frames and drain the socket until `ready` accepts the bytes.
    fn drive_until(
        sink: &mut StreamSink,
        client: &mut TcpStream,
        frame: &Frame,
        into: &mut Vec<u8>,
        ready: impl Fn(&[u8]) -> bool,
    ) {
        let deadline = Instant::now() + Duration::from_secs(10);
        while Instant::now() < deadline {
            sink.write(frame).expect("write a stream frame");
            read_available(client, into);
            if ready(into) {
                return;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        panic!("the stream did not reach the expected state");
    }

    fn has_box(bytes: &[u8], name: &[u8; 4]) -> bool {
        bytes.windows(4).any(|kind| kind == name)
    }

    /// The `tfdt` base media decode time, in the media timescale, of the first
    /// track fragment. A freshly spawned ffmpeg starts at zero.
    fn tfdt_base_decode_time(bytes: &[u8]) -> Option<u64> {
        let at = bytes.windows(4).position(|kind| kind == b"tfdt")? + 4;
        let version = *bytes.get(at)?;
        let start = at + 4; // version and flags
        if version == 1 {
            let raw: [u8; 8] = bytes.get(start..start + 8)?.try_into().ok()?;
            Some(u64::from_be_bytes(raw))
        } else {
            let raw: [u8; 4] = bytes.get(start..start + 4)?.try_into().ok()?;
            Some(u64::from(u32::from_be_bytes(raw)))
        }
    }

    #[test]
    fn a_discontinuity_keeps_the_stream_client_and_restarts_at_zero() {
        if !ffmpeg_available() {
            eprintln!("skipping: ffmpeg is not installed");
            return;
        }
        let mut sink = StreamSink::bind(
            0,
            StreamFormat::Fmp4,
            64,
            48,
            FrameRate::hz(30),
            None,
            DEFAULT_STREAM_MAX_HEIGHT,
        )
        .expect("bind the stream sink");
        let mut client = attach_stream_client(&mut sink);
        let frame = stream_test_frame(64, 48, 128);

        let mut received = Vec::new();
        drive_until(&mut sink, &mut client, &frame, &mut received, |bytes| {
            has_box(bytes, b"ftyp") && has_box(bytes, b"moof")
        });
        assert!(sink.encoder.is_some(), "the first stream spawned ffmpeg");

        // A seek: keep the viewer and the bound listener, replace the encoder
        // at once so ffmpeg's startup overlaps the engine's decode to the
        // target. The next frame goes into the already-spawned encoder.
        sink.discontinuity(0.0);
        assert!(sink.has_client(), "a discontinuity keeps the client");
        assert!(
            sink.encoder.is_some(),
            "a discontinuity spawns the replacement encoder before the next frame"
        );
        assert!(
            sink.client.as_ref().expect("the client").pending.is_empty(),
            "bytes from the old timeline are discarded"
        );

        // Discard anything the old encoder left in the socket, then read the
        // restarted stream on the same connection.
        let mut stale = Vec::new();
        read_available(&mut client, &mut stale);
        let mut restarted = Vec::new();
        drive_until(&mut sink, &mut client, &frame, &mut restarted, |bytes| {
            has_box(bytes, b"ftyp") && has_box(bytes, b"moov") && has_box(bytes, b"moof")
        });
        assert!(sink.has_client(), "the restarted stream reuses the client");
        assert!(
            sink.encoder.is_some(),
            "the restarted stream spawned ffmpeg"
        );
        assert_eq!(
            tfdt_base_decode_time(&restarted),
            Some(0),
            "the restarted fragment begins at PTS 0"
        );
        sink.finish().expect("finish");
    }

    #[test]
    fn a_discontinuity_spawns_the_encoder_before_the_first_post_seek_frame() {
        if !ffmpeg_available() {
            eprintln!("skipping: ffmpeg is not installed");
            return;
        }
        let mut sink = StreamSink::bind(
            0,
            StreamFormat::Fmp4,
            64,
            48,
            FrameRate::hz(30),
            None,
            DEFAULT_STREAM_MAX_HEIGHT,
        )
        .expect("bind the stream sink");
        let mut client = attach_stream_client(&mut sink);
        let frame = stream_test_frame(64, 48, 128);

        let mut received = Vec::new();
        drive_until(&mut sink, &mut client, &frame, &mut received, |bytes| {
            has_box(bytes, b"ftyp") && has_box(bytes, b"moof")
        });
        assert!(sink.encoder.is_some(), "the first stream spawned ffmpeg");

        // The seek respawns the encoder eagerly, so the first frame after it is
        // written into an encoder that is already warm; ffmpeg's ~177 ms
        // startup runs under the engine's decode to the target.
        sink.discontinuity(0.0);
        assert!(sink.has_client(), "a discontinuity keeps the client");
        assert!(
            sink.encoder.is_some(),
            "a discontinuity spawns the encoder before the first post-seek frame"
        );

        // The already-spawned encoder produces a fresh container at PTS 0 with
        // no second spawn on the first frame.
        let mut stale = Vec::new();
        read_available(&mut client, &mut stale);
        let mut restarted = Vec::new();
        drive_until(&mut sink, &mut client, &frame, &mut restarted, |bytes| {
            has_box(bytes, b"ftyp") && has_box(bytes, b"moov") && has_box(bytes, b"moof")
        });
        assert!(sink.has_client(), "the restarted stream reuses the client");
        assert!(
            sink.encoder.is_some(),
            "the first post-seek frame used the eager encoder"
        );
        assert_eq!(
            tfdt_base_decode_time(&restarted),
            Some(0),
            "the restarted fragment begins at PTS 0"
        );
        sink.finish().expect("finish");
    }

    // ---- the stream sink's audio ---------------------------------------------

    #[test]
    fn stream_fill_fills_dropped_slots_but_not_ordinary_frames() {
        let fps = FrameRate::hz(24);
        let step = 1_000_000_000i64 / 24;
        assert_eq!(stream_fill(0, 0, fps, 0), 1, "the first frame fills one slot");
        assert_eq!(stream_fill(0, step, fps, 1), 1, "an ordinary frame fills one");
        assert_eq!(stream_fill(0, step * 2, fps, 2), 1, "still one");
        assert_eq!(stream_fill(0, step * 3, fps, 2), 2, "a dropped slot is repeated");
        assert_eq!(stream_fill(0, step * 100, fps, 2), STREAM_FILL_MAX, "a long gap is capped");
    }

    #[test]
    fn the_muxed_audio_follows_the_first_encoded_frame() {
        // A relay that attaches 3 s late: the picture starts at 3 s, so the
        // sound must too; keeping the 0 s seek target would run the audio 3 s
        // ahead.
        assert_eq!(audio_start_for_first_frame(0.0, 3_000_000_000), 3.0);
        // A seek whose first frame is the target keeps it (no float drift).
        assert_eq!(audio_start_for_first_frame(600.0, 600_000_000_001), 600.0);
        // A negative pts clamps to zero.
        assert_eq!(audio_start_for_first_frame(0.0, -5), 0.0);
    }

    #[test]
    fn a_short_audio_start_is_trimmed_not_seeked() {
        // An AVI input seek below one second jumps to the next keyframe, which
        // put the sound ~0.4 s behind the picture until a seek. The short head
        // is trimmed after the input instead.
        let audio = StreamAudio {
            path: PathBuf::from("/tmp/song.avi"),
            start_seconds: 0.04,
            filter: None,
        };
        let args = stream_arguments(
            StreamFormat::Fmp4,
            640,
            360,
            FrameRate::hz(30),
            Some(&audio),
        )
        .expect("arguments");
        assert!(!args.contains(&"-ss".to_string()), "no short input seek");
        let at = args
            .iter()
            .position(|arg| arg == "-af")
            .expect("a trim filter");
        assert_eq!(args[at + 1], "atrim=start=0.04,asetpts=PTS-STARTPTS");
    }

    #[test]
    fn a_zero_audio_start_needs_neither_seek_nor_trim() {
        let audio = StreamAudio {
            path: PathBuf::from("/tmp/song.avi"),
            start_seconds: 0.0,
            filter: None,
        };
        let args = stream_arguments(
            StreamFormat::Fmp4,
            640,
            360,
            FrameRate::hz(30),
            Some(&audio),
        )
        .expect("arguments");
        assert!(!args.contains(&"-ss".to_string()), "no seek at zero");
        assert!(!args.contains(&"-af".to_string()), "no trim at zero");
    }

    #[test]
    fn a_short_trim_keeps_the_effect_chain() {
        let audio = StreamAudio {
            path: PathBuf::from("/tmp/song.avi"),
            start_seconds: 0.5,
            filter: Some("equalizer=f=1000:t=q:w=1:g=3".to_string()),
        };
        let args = stream_arguments(
            StreamFormat::Fmp4,
            640,
            360,
            FrameRate::hz(30),
            Some(&audio),
        )
        .expect("arguments");
        assert!(!args.contains(&"-ss".to_string()), "no short input seek");
        let at = args
            .iter()
            .position(|arg| arg == "-af")
            .expect("-af is present");
        assert_eq!(
            args[at + 1],
            "atrim=start=0.5,asetpts=PTS-STARTPTS,equalizer=f=1000:t=q:w=1:g=3"
        );
    }

    #[test]
    fn the_muxed_audio_carries_the_filter_chain() {
        let audio = StreamAudio {
            path: PathBuf::from("/tmp/song.avi"),
            start_seconds: 1.5,
            filter: Some("equalizer=f=1000:t=q:w=1:g=3".to_string()),
        };
        let args = stream_arguments(
            StreamFormat::Fmp4,
            640,
            360,
            FrameRate::hz(30),
            Some(&audio),
        )
        .expect("arguments");
        let at = args
            .iter()
            .position(|arg| arg == "-af")
            .expect("-af is present");
        assert_eq!(args[at + 1], "equalizer=f=1000:t=q:w=1:g=3");
    }

    #[test]
    fn stream_arguments_carry_the_source_audio() {
        let audio = StreamAudio {
            path: PathBuf::from("/tmp/song.avi"),
            start_seconds: 1.5,
            filter: None,
        };
        let fmp4 = stream_arguments(
            StreamFormat::Fmp4,
            640,
            360,
            FrameRate::hz(30),
            Some(&audio),
        )
        .expect("fmp4 arguments");
        // The source file is a second input, seeked to the timeline start.
        let seek = fmp4.iter().position(|a| a == "-ss").expect("an input seek");
        assert_eq!(
            fmp4[seek + 1],
            "1.5",
            "the audio starts where the picture does"
        );
        assert_eq!(fmp4[seek + 2], "-i");
        assert_eq!(fmp4[seek + 3], "/tmp/song.avi");
        // The raw video stdin is mapped first, the file's audio optionally second.
        let map = fmp4.iter().position(|a| a == "-map").expect("a map flag");
        assert_eq!(fmp4[map + 1], "0:v:0");
        assert_eq!(fmp4[map + 2], "-map");
        assert_eq!(fmp4[map + 3], "1:a:0?", "a silent file maps no audio");
        // AAC at 128 kbit/s, and no `-an` turning the sound off.
        let codec = fmp4
            .iter()
            .position(|a| a == "-c:a")
            .expect("an audio codec");
        assert_eq!(fmp4[codec + 1], "aac");
        let bitrate = fmp4
            .iter()
            .position(|a| a == "-b:a")
            .expect("an audio bitrate");
        assert_eq!(fmp4[bitrate + 1], "128k");
        assert!(!fmp4.contains(&"-an".to_string()), "audio is mapped in");
        // The picture contract is untouched.
        assert!(fmp4.contains(&"zerolatency".to_string()));
        assert_eq!(fmp4[fmp4.len() - 3..].to_vec(), vec!["-f", "mp4", "pipe:1"]);

        let webm = stream_arguments(
            StreamFormat::Webm,
            640,
            360,
            FrameRate::hz(30),
            Some(&audio),
        )
        .expect("webm arguments");
        let codec = webm
            .iter()
            .position(|a| a == "-c:a")
            .expect("an audio codec");
        assert_eq!(webm[codec + 1], "libopus");
        assert!(!webm.contains(&"-an".to_string()));
        assert_eq!(
            webm[webm.len() - 3..].to_vec(),
            vec!["-f", "webm", "pipe:1"]
        );
    }

    fn ffprobe_available() -> bool {
        Command::new("ffprobe")
            .arg("-version")
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map(|status| status.success())
            .unwrap_or(false)
    }

    /// A 2 s AVI, with a 440 Hz tone or silent, to stand in for a source file.
    fn make_audio_fixture(dir: &Path, with_audio: bool) -> PathBuf {
        let path = dir.join(if with_audio {
            "with-audio.avi"
        } else {
            "silent.avi"
        });
        let mut command = Command::new("ffmpeg");
        command.args([
            "-y",
            "-hide_banner",
            "-loglevel",
            "error",
            "-f",
            "lavfi",
            "-i",
            "testsrc=size=160x120:rate=30:duration=2",
        ]);
        if with_audio {
            command.args(["-f", "lavfi", "-i", "sine=frequency=440:duration=2"]);
        }
        command.args(["-c:v", "mpeg4", "-q:v", "5"]);
        if with_audio {
            command.args(["-c:a", "mp3", "-b:a", "128k", "-shortest"]);
        }
        command.arg(&path);
        let status = command.status().expect("run ffmpeg to build the fixture");
        assert!(status.success(), "ffmpeg could not build the fixture");
        path
    }

    fn write_capture(dir: &Path, name: &str, bytes: &[u8]) -> PathBuf {
        let path = dir.join(name);
        fs::write(&path, bytes).expect("write the capture");
        path
    }

    fn ffprobe_stream_types(path: &Path) -> Vec<String> {
        let output = Command::new("ffprobe")
            .args([
                "-v",
                "error",
                "-show_entries",
                "stream=codec_type",
                "-of",
                "csv=p=0",
            ])
            .arg(path)
            .output()
            .expect("run ffprobe");
        String::from_utf8_lossy(&output.stdout)
            .lines()
            .map(|line| line.trim().trim_end_matches(',').to_string())
            .filter(|line| !line.is_empty())
            .collect()
    }

    /// The first presentation timestamp of one stream, in seconds.
    fn ffprobe_first_pts(path: &Path, stream: &str) -> Option<f64> {
        let output = Command::new("ffprobe")
            .args([
                "-v",
                "error",
                "-select_streams",
                stream,
                "-show_entries",
                "packet=pts_time",
                "-of",
                "csv=p=0",
                "-read_intervals",
                "%+#1",
            ])
            .arg(path)
            .output()
            .ok()?;
        String::from_utf8_lossy(&output.stdout)
            .lines()
            .next()
            .map(|line| line.trim().trim_end_matches(',').to_string())
            .and_then(|value| value.parse::<f64>().ok())
    }

    fn moof_count(bytes: &[u8]) -> usize {
        bytes.windows(4).filter(|window| *window == b"moof").count()
    }

    /// Drive a sink until at least two fragments have crossed the socket: more
    /// than the `moov` that declares the tracks, so packets are in the capture
    /// too. Bounded, reading each iteration, so a stalled decoder cannot hang.
    fn drive_two_fragments(
        sink: &mut StreamSink,
        client: &mut TcpStream,
        frame: &Frame,
    ) -> Vec<u8> {
        let deadline = Instant::now() + Duration::from_secs(15);
        let mut received = Vec::new();
        while Instant::now() < deadline {
            sink.write(frame).expect("write a stream frame");
            read_available(client, &mut received);
            if has_box(&received, b"ftyp")
                && has_box(&received, b"moov")
                && moof_count(&received) >= 2
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        received
    }

    #[test]
    fn the_stream_sink_carries_the_source_audio() {
        if !ffmpeg_available() || !ffprobe_available() {
            eprintln!("skipping: ffmpeg/ffprobe is not installed");
            return;
        }
        let dir = temp_dir("stream-audio");
        let source = make_audio_fixture(&dir, true);
        let mut sink = StreamSink::bind(
            0,
            StreamFormat::Fmp4,
            160,
            120,
            FrameRate::hz(30),
            Some(source),
            DEFAULT_STREAM_MAX_HEIGHT,
        )
        .expect("bind the stream sink with audio");
        let mut client = attach_stream_client(&mut sink);
        let frame = stream_test_frame(160, 120, 100);

        let received = drive_two_fragments(&mut sink, &mut client, &frame);
        assert!(has_box(&received, b"moov"), "the stream wrote a moov");
        sink.finish().expect("finish");

        let capture = write_capture(&dir, "capture.mp4", &received);
        let kinds = ffprobe_stream_types(&capture);
        assert!(
            kinds.contains(&"video".to_string()),
            "the capture carries video: {kinds:?}"
        );
        assert!(
            kinds.contains(&"audio".to_string()),
            "the source's audio is muxed in: {kinds:?}"
        );

        // The measured A/V start: the first audio and video packets must agree
        // within the 40 ms drift gate, with no extra timestamps flags.
        let video = ffprobe_first_pts(&capture, "v:0").expect("a first video packet");
        let audio = ffprobe_first_pts(&capture, "a:0").expect("a first audio packet");
        assert!(
            (audio - video).abs() < 0.040,
            "the first audio/video pts delta is {:.4}s (video {video}, audio {audio})",
            (audio - video).abs()
        );
        fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn a_seek_restarts_the_stream_audio_at_the_target() {
        if !ffmpeg_available() || !ffprobe_available() {
            eprintln!("skipping: ffmpeg/ffprobe is not installed");
            return;
        }
        let dir = temp_dir("stream-seek-audio");
        let source = make_audio_fixture(&dir, true);
        let mut sink = StreamSink::bind(
            0,
            StreamFormat::Fmp4,
            160,
            120,
            FrameRate::hz(30),
            Some(source),
            DEFAULT_STREAM_MAX_HEIGHT,
        )
        .expect("bind the stream sink with audio");
        let mut client = attach_stream_client(&mut sink);
        let frame = stream_test_frame(160, 120, 100);
        let _first = drive_two_fragments(&mut sink, &mut client, &frame);
        assert!(sink.encoder.is_some(), "the first stream spawned ffmpeg");

        // The worker seeks to 1.0 s: the picture restarts at zero and the sound
        // must be seeked to the same place in the file, not back to the start.
        sink.discontinuity(1.0);
        assert!(sink.has_client(), "a discontinuity keeps the client");
        assert!(sink.encoder.is_some(), "the seek spawns a fresh encoder");
        assert_eq!(sink.audio_start_seconds, 1.0);
        let audio = sink.audio.as_ref().map(|path| StreamAudio {
            path: path.clone(),
            start_seconds: sink.audio_start_seconds,
            filter: None,
        });
        let arguments = stream_arguments(
            sink.format,
            sink.width,
            sink.height,
            sink.fps,
            audio.as_ref(),
        )
        .expect("the restarted encoder's arguments");
        let seek = arguments
            .iter()
            .position(|a| a == "-ss")
            .expect("an input seek");
        assert_eq!(arguments[seek + 1], "1", "the audio seeks to the target");

        let mut stale = Vec::new();
        read_available(&mut client, &mut stale);
        let restarted = drive_two_fragments(&mut sink, &mut client, &frame);
        sink.finish().expect("finish");

        let capture = write_capture(&dir, "restarted.mp4", &restarted);
        let kinds = ffprobe_stream_types(&capture);
        assert!(
            kinds.contains(&"audio".to_string()),
            "the restarted stream still carries audio: {kinds:?}"
        );
        assert!(
            kinds.contains(&"video".to_string()),
            "the restarted stream still carries video: {kinds:?}"
        );
        fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn a_source_without_audio_stays_video_only() {
        if !ffmpeg_available() || !ffprobe_available() {
            eprintln!("skipping: ffmpeg/ffprobe is not installed");
            return;
        }
        let dir = temp_dir("stream-silent");
        let source = make_audio_fixture(&dir, false);
        let mut sink = StreamSink::bind(
            0,
            StreamFormat::Fmp4,
            160,
            120,
            FrameRate::hz(30),
            Some(source),
            DEFAULT_STREAM_MAX_HEIGHT,
        )
        .expect("bind the stream sink with a silent source");
        let mut client = attach_stream_client(&mut sink);
        let frame = stream_test_frame(160, 120, 100);

        let mut received = Vec::new();
        drive_until(&mut sink, &mut client, &frame, &mut received, |bytes| {
            has_box(bytes, b"ftyp") && has_box(bytes, b"moov") && has_box(bytes, b"moof")
        });
        sink.finish().expect("finish");

        let capture = write_capture(&dir, "silent.mp4", &received);
        let kinds = ffprobe_stream_types(&capture);
        assert!(
            kinds.contains(&"video".to_string()),
            "a silent source still streams video: {kinds:?}"
        );
        assert!(
            !kinds.contains(&"audio".to_string()),
            "`1:a:0?` adds no track for a silent file: {kinds:?}"
        );
        fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn a_shape_change_drops_the_stream_client_and_encoder() {
        let mut sink = StreamSink::bind(
            0,
            StreamFormat::Fmp4,
            64,
            48,
            FrameRate::hz(30),
            None,
            DEFAULT_STREAM_MAX_HEIGHT,
        )
        .expect("bind the stream sink");
        let _client = attach_stream_client(&mut sink);
        assert!(sink.has_client());

        // A switched program changed shape; a mid-stream change is not
        // readable, so the viewer and any encoder are dropped.
        let other = Frame::new(32, 24, 0);
        sink.write(&other).expect("write the new shape");
        assert!(!sink.has_client(), "a shape change drops the client");
        assert!(sink.encoder.is_none(), "a shape change drops the encoder");
        assert_eq!((sink.width, sink.height), (32, 24));
    }

    #[test]
    fn a_slow_stream_client_drops_the_client_and_encoder() {
        if !ffmpeg_available() {
            eprintln!("skipping: ffmpeg is not installed");
            return;
        }
        let mut sink = StreamSink::bind(
            0,
            StreamFormat::Fmp4,
            64,
            48,
            FrameRate::hz(30),
            None,
            DEFAULT_STREAM_MAX_HEIGHT,
        )
        .expect("bind the stream sink");
        let _client = attach_stream_client(&mut sink);
        let frame = stream_test_frame(64, 48, 64);
        for _ in 0..200 {
            sink.write(&frame).expect("write a stream frame");
            if sink.encoder.is_some() {
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(sink.encoder.is_some(), "the stream spawned ffmpeg");

        // The viewer is not reading: queue it far past the cap so the next
        // drain disowns it. Queue well over the cap (several times) because the
        // kernel's loopback send/receive buffers can absorb a few megabytes of a
        // small frame before userspace sees backpressure.
        {
            let client = sink.client.as_mut().expect("the client");
            client.pending = vec![0u8; STREAM_MAX_PENDING_BYTES * 4];
            client.offset = 0;
        }
        let deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < deadline && sink.has_client() {
            sink.write(&frame).expect("write a stream frame");
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(!sink.has_client(), "a slow client is dropped");
        assert!(sink.encoder.is_none(), "a slow client's encoder is dropped");
    }

    #[test]
    fn an_encoder_fault_drops_the_stream_client_and_encoder() {
        if !ffmpeg_available() {
            eprintln!("skipping: ffmpeg is not installed");
            return;
        }
        let mut sink = StreamSink::bind(
            0,
            StreamFormat::Fmp4,
            64,
            48,
            FrameRate::hz(30),
            None,
            DEFAULT_STREAM_MAX_HEIGHT,
        )
        .expect("bind the stream sink");
        let _client = attach_stream_client(&mut sink);
        let frame = stream_test_frame(64, 48, 32);
        for _ in 0..200 {
            sink.write(&frame).expect("write a stream frame");
            if sink.encoder.is_some() {
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(sink.encoder.is_some(), "the stream spawned ffmpeg");

        // A dead encoder (its stdin gone, as after a broken pipe) is a stream
        // fault: the viewer goes with it and the graph keeps running.
        sink.encoder.as_mut().expect("the encoder").stdin = None;
        sink.write(&frame)
            .expect("a stream fault is not a graph error");
        assert!(!sink.has_client(), "an encoder fault drops the client");
        assert!(sink.encoder.is_none(), "an encoder fault drops the encoder");
    }

    #[test]
    fn a_discontinuity_leaves_an_mjpeg_broadcast_untouched() {
        if !ffmpeg_available() {
            eprintln!("skipping: ffmpeg is not installed");
            return;
        }
        let mut sink = BroadcastSink::bind_loopback_with_format(BroadcastFormat::Mjpeg)
            .expect("bind an MJPEG broadcast");
        let addr = sink.local_addr().expect("the bound address");
        let _client = TcpStream::connect(addr).expect("connect the viewer");
        for _ in 0..200 {
            sink.accept_clients().expect("accept the viewer");
            if sink.has_clients() {
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(sink.has_clients(), "the viewer attached");

        // MJPEG frames are independent, so a discontinuity changes nothing:
        // the viewer and the encoder both stay.
        let frame = mjpeg_sample_frame(0);
        let deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < deadline && sink.encoder.is_none() {
            match sink.write(&frame) {
                Ok(()) => {}
                Err(SinkError::Record(message)) => {
                    eprintln!("skipping the MJPEG broadcast test: {message}");
                    return;
                }
                Err(error) => panic!("write an MJPEG frame: {error}"),
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(sink.encoder.is_some(), "the MJPEG encoder is up");
        let viewers = sink.client_count();
        sink.discontinuity(0.0);
        assert_eq!(sink.client_count(), viewers, "viewers are kept");
        assert!(sink.encoder.is_some(), "the MJPEG encoder is kept");
        sink.finish().expect("finish");
    }
}

//! Where frames go.
//!
//! A [`Sink`] is the back of the frame graph. Two sinks live here: a PNG file
//! writer, so a plan can be eyeballed without a decoder, and a loopback preview
//! that streams raw RGBA frames to one local client. Both use only the standard
//! library.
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
use std::io::Write;
use std::net::{Ipv4Addr, SocketAddr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::time::Duration;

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
}

impl fmt::Display for SinkError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            SinkError::Io(message) => write!(f, "sink I/O failed: {message}"),
            SinkError::InvalidFrame(message) => write!(f, "sink rejected the frame: {message}"),
            SinkError::AlreadyFinished => write!(f, "sink is already finished"),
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
            fs::create_dir_all(parent).map_err(|error| {
                SinkError::Io(format!("create {}: {error}", parent.display()))
            })?;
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
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, port)).map_err(|error| {
            SinkError::Io(format!("bind preview on 127.0.0.1:{port}: {error}"))
        })?;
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_dir(tag: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("the clock is after the epoch")
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "jawn-video-{tag}-{}-{nanos}",
            std::process::id()
        ));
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
        assert_eq!(sink.path_for(0), Path::new("/tmp/jawn-video-paths/shot_000000.png"));
        assert_eq!(sink.path_for(41), Path::new("/tmp/jawn-video-paths/shot_000041.png"));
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
        sink.write(&sample_frame()).expect("no client is not an error");
        assert_eq!(sink.sequence(), 0);
        assert!(!sink.has_client());
    }
}

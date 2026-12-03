//! The v1 wire contract: hello/welcome, the Motion JPEG frame, and the input
//! vocabulary.
//!
//! Parsing is deliberately lenient per message and strict per field: an event
//! whose `t` is unknown, whose key name is unknown, or whose shape is wrong is
//! dropped, because the contract says unknown events are ignored. A batch with
//! too many events or too many bytes is rejected as a whole, because guessing
//! about a hostile batch is worse than refusing it.

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::keys::{parse_key_spec, valid_key_spec};

pub const PROTOCOL_VERSION: u32 = 1;

/// `MVII` little-endian: the house's existing Motion JPEG frame magic.
pub const FRAME_MAGIC: u32 = 0x4D56_4944;
pub const FRAME_HEADER_LEN: usize = 16;

pub const MAX_EVENTS: usize = 300;
pub const MAX_TEXT_BYTES: usize = 4096;
pub const MAX_REL: f64 = 2000.0;
pub const MAX_INPUT_FRAME_BYTES: usize = 64 * 1024;
pub const MAX_PICTURE_BYTES: usize = 8 * 1024 * 1024;
pub const MAX_IMAGE_BYTES: usize = 4 * 1024 * 1024;

/// The webcam binary message: ASCII `JCAM`, the source (`0` agent, `1` viewer),
/// a sequence, the dimensions, then one independent JPEG.
pub const CAMERA_MAGIC: u32 = 0x4D41_434A;
pub const CAMERA_HEADER_LEN: usize = 13;
pub const CAMERA_SOURCE_AGENT: u8 = 0;
pub const CAMERA_SOURCE_VIEWER: u8 = 1;

/// The audio contract: 16 kHz mono signed-16-bit little-endian PCM, carried as
/// base64 in JSON. One chunk is at most `AUDIO_CHUNK_BYTES` (50 ms).
pub const AUDIO_RATE: u32 = 16_000;
pub const AUDIO_CHANNELS: u16 = 1;
pub const AUDIO_FORMAT: &str = "s16le";
pub const AUDIO_CHUNK_BYTES: usize = 1_600;

// ---------------------------------------------------------------- handshake

fn hello_type() -> String {
    "hello".to_string()
}

fn welcome_type() -> String {
    "welcome".to_string()
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AgentInfo {
    pub id: String,
    pub name: String,
    pub os: String,
    pub arch: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Screen {
    pub w: u32,
    pub h: u32,
    pub scale: f64,
    pub dpi: u32,
    pub monitor: u32,
}

impl Screen {
    pub fn new(w: u32, h: u32) -> Self {
        Self {
            w,
            h,
            scale: 1.0,
            dpi: 96,
            monitor: 0,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Hello {
    #[serde(rename = "type", default = "hello_type")]
    pub kind: String,
    pub version: u32,
    pub agent: AgentInfo,
    pub screen: Screen,
    #[serde(default)]
    pub caps: Vec<String>,
    pub fps: u32,
}

/// The caps a build can actually service. The clipboard is text-only and needs
/// the Win32 clipboard; the non-Windows harness omits it rather than promising
/// an error for something the viewer could not use.
pub fn caps(clipboard: bool) -> Vec<String> {
    caps_for(clipboard, false, false)
}

/// The caps a real build advertises: the clipboard, two-way audio and a webcam,
/// each only when the host can service it.
pub fn caps_for(clipboard: bool, audio: bool, camera: bool) -> Vec<String> {
    let mut caps = vec!["jpeg".to_string(), "input".to_string()];
    if clipboard {
        caps.push("clipboard".to_string());
    }
    if audio {
        caps.push("audio".to_string());
    }
    if camera {
        caps.push("camera".to_string());
    }
    caps
}

impl Hello {
    /// The conformance sample: every cap the v1 Windows endpoint implements.
    /// `--check` prints this on any host, so the contract shape stays visible.
    pub fn new(agent: AgentInfo, screen: Screen, fps: u32) -> Self {
        Self::with_caps(agent, screen, fps, true)
    }

    /// The hello this host can actually service. The Linux harness omits the
    /// clipboard because it has no Win32 clipboard; a Viewer must not send
    /// clipboard events for a cap it did not see.
    pub fn platform(agent: AgentInfo, screen: Screen, fps: u32) -> Self {
        Self::with_caps(agent, screen, fps, cfg!(windows))
    }

    fn with_caps(agent: AgentInfo, screen: Screen, fps: u32, clipboard: bool) -> Self {
        Self {
            kind: hello_type(),
            version: PROTOCOL_VERSION,
            agent,
            screen,
            caps: caps(clipboard),
            fps,
        }
    }

    /// Add a cap the host really services (audio, camera).
    pub fn add_cap(&mut self, cap: &str) {
        if !self.caps.iter().any(|have| have == cap) {
            self.caps.push(cap.to_string());
        }
    }
}

// ---------------------------------------------------------------- branding

/// The House mark the viewer sends so the customer-facing panel wears the house
/// it is sharing with, not a generic JawnOS window. `rgba` is base64 of tightly
/// packed, top-down RGBA (width * height * 4), already scaled by the viewer to a
/// sensible panel size, so the agent needs no image decoder for it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BrandLogo {
    pub w: u32,
    pub h: u32,
    pub rgba: String,
}

/// The Manager's active theme, resolved to plain colours by the viewer. An empty
/// field means "keep the default".
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BrandTheme {
    #[serde(default)]
    pub ink: String,
    #[serde(default)]
    pub panel: String,
    #[serde(default)]
    pub line: String,
    #[serde(default)]
    pub accent: String,
    #[serde(default)]
    pub corner: u32,
}

/// Optional `welcome.brand`. An older viewer omits it and the agent keeps its
/// own neutral panel.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Default)]
pub struct Brand {
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub logo: Option<BrandLogo>,
    #[serde(default)]
    pub theme: Option<BrandTheme>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Welcome {
    #[serde(rename = "type", default = "welcome_type")]
    pub kind: String,
    pub version: u32,
    #[serde(default)]
    pub session: String,
    #[serde(default)]
    pub fps: u32,
    #[serde(default)]
    pub quality: u32,
    #[serde(default)]
    pub clipboard: bool,
    /// Optional House branding for the customer-facing panel.
    #[serde(default)]
    pub brand: Option<Brand>,
    /// The viewer can play agent microphone audio.
    #[serde(default)]
    pub audio: bool,
    /// The viewer can show agent camera frames.
    #[serde(default)]
    pub camera: bool,
}

// -------------------------------------------------------------------- frame

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FrameError {
    TooShort,
    BadMagic(u32),
}

impl std::fmt::Display for FrameError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::TooShort => write!(f, "frame header is shorter than {FRAME_HEADER_LEN} bytes"),
            Self::BadMagic(magic) => {
                write!(f, "frame magic is {magic:#010x}, not {FRAME_MAGIC:#010x}")
            }
        }
    }
}

impl std::error::Error for FrameError {}

/// The 16-byte header `perl/Music/03_remote_video.pl:274` prepends:
/// LE u32 magic, LE f64 media seconds, LE u32 seq.
pub fn encode_frame_header(media_seconds: f64, seq: u32) -> [u8; FRAME_HEADER_LEN] {
    let mut header = [0u8; FRAME_HEADER_LEN];
    header[0..4].copy_from_slice(&FRAME_MAGIC.to_le_bytes());
    header[4..12].copy_from_slice(&media_seconds.to_le_bytes());
    header[12..16].copy_from_slice(&seq.to_le_bytes());
    header
}

pub fn decode_frame_header(buf: &[u8]) -> Result<(f64, u32), FrameError> {
    if buf.len() < FRAME_HEADER_LEN {
        return Err(FrameError::TooShort);
    }
    let magic = u32::from_le_bytes(buf[0..4].try_into().expect("4 bytes"));
    if magic != FRAME_MAGIC {
        return Err(FrameError::BadMagic(magic));
    }
    let media = f64::from_le_bytes(buf[4..12].try_into().expect("8 bytes"));
    let seq = u32::from_le_bytes(buf[12..16].try_into().expect("4 bytes"));
    Ok((media, seq))
}

pub fn build_frame(media_seconds: f64, seq: u32, jpeg: &[u8]) -> Vec<u8> {
    let mut frame = Vec::with_capacity(FRAME_HEADER_LEN + jpeg.len());
    frame.extend_from_slice(&encode_frame_header(media_seconds, seq));
    frame.extend_from_slice(jpeg);
    frame
}

pub fn looks_like_jpeg(bytes: &[u8]) -> bool {
    bytes.len() >= 3 && bytes[0..3] == [0xFF, 0xD8, 0xFF]
}

/// One webcam message split into its header and JPEG.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CameraMessage<'a> {
    pub source: u8,
    pub seq: u32,
    pub width: u16,
    pub height: u16,
    pub jpeg: &'a [u8],
}

/// LE u32 `JCAM`, u8 source, LE u32 seq, LE u16 width, LE u16 height.
pub fn encode_camera_header(
    source: u8,
    seq: u32,
    width: u16,
    height: u16,
) -> [u8; CAMERA_HEADER_LEN] {
    let mut header = [0u8; CAMERA_HEADER_LEN];
    header[0..4].copy_from_slice(&CAMERA_MAGIC.to_le_bytes());
    header[4] = source;
    header[5..9].copy_from_slice(&seq.to_le_bytes());
    header[9..11].copy_from_slice(&width.to_le_bytes());
    header[11..13].copy_from_slice(&height.to_le_bytes());
    header
}

pub fn build_camera(source: u8, seq: u32, width: u16, height: u16, jpeg: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(CAMERA_HEADER_LEN + jpeg.len());
    out.extend_from_slice(&encode_camera_header(source, seq, width, height));
    out.extend_from_slice(jpeg);
    out
}

pub fn decode_camera(buf: &[u8]) -> Result<CameraMessage<'_>, FrameError> {
    if buf.len() < CAMERA_HEADER_LEN {
        return Err(FrameError::TooShort);
    }
    let magic = u32::from_le_bytes(buf[0..4].try_into().expect("4 bytes"));
    if magic != CAMERA_MAGIC {
        return Err(FrameError::BadMagic(magic));
    }
    Ok(CameraMessage {
        source: buf[4],
        seq: u32::from_le_bytes(buf[5..9].try_into().expect("4 bytes")),
        width: u16::from_le_bytes(buf[9..11].try_into().expect("2 bytes")),
        height: u16::from_le_bytes(buf[11..13].try_into().expect("2 bytes")),
        jpeg: &buf[CAMERA_HEADER_LEN..],
    })
}

/// Uppercase, space-separated hex. The contract's conformance vector is written
/// this way, so `--check` and the tests can compare it byte for byte.
pub fn hex(bytes: &[u8]) -> String {
    use std::fmt::Write;
    let mut out = String::with_capacity(bytes.len() * 3);
    for (i, byte) in bytes.iter().enumerate() {
        if i > 0 {
            out.push(' ');
        }
        let _ = write!(out, "{byte:02X}");
    }
    out
}

pub fn frame_header_hex(media_seconds: f64, seq: u32) -> String {
    hex(&encode_frame_header(media_seconds, seq))
}

// -------------------------------------------------------------------- input

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Button {
    Left,
    Middle,
    Right,
}

/// The wire's `d`: the controller sends `1`/`0`, a test or another sender may
/// send a JSON boolean. Both are accepted; output is the contract's integer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Flag(pub bool);

impl From<bool> for Flag {
    fn from(value: bool) -> Self {
        Self(value)
    }
}

impl From<Flag> for bool {
    fn from(value: Flag) -> Self {
        value.0
    }
}

impl Serialize for Flag {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_u8(u8::from(self.0))
    }
}

impl<'de> Deserialize<'de> for Flag {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct FlagVisitor;

        impl<'de> serde::de::Visitor<'de> for FlagVisitor {
            type Value = Flag;

            fn expecting(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                formatter.write_str("0, 1, true or false")
            }

            fn visit_bool<E: serde::de::Error>(self, value: bool) -> Result<Flag, E> {
                Ok(Flag(value))
            }

            fn visit_u64<E: serde::de::Error>(self, value: u64) -> Result<Flag, E> {
                Ok(Flag(value != 0))
            }

            fn visit_i64<E: serde::de::Error>(self, value: i64) -> Result<Flag, E> {
                Ok(Flag(value != 0))
            }
        }

        deserializer.deserialize_any(FlagVisitor)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum ClipboardKind {
    #[default]
    Text,
    Image,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "t")]
pub enum InputEvent {
    #[serde(rename = "move")]
    Move { x: f64, y: f64 },
    #[serde(rename = "move_rel")]
    MoveRel { dx: f64, dy: f64 },
    #[serde(rename = "button")]
    Button { b: Button, d: Flag },
    #[serde(rename = "wheel")]
    Wheel { dy: f64, dx: f64 },
    #[serde(rename = "key")]
    Key {
        k: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        d: Option<Flag>,
    },
    #[serde(rename = "type")]
    Type { s: String },
    #[serde(rename = "release")]
    Release,
    #[serde(rename = "clipboard_get")]
    ClipboardGet,
    #[serde(rename = "clipboard_set")]
    ClipboardSet {
        #[serde(default)]
        kind: ClipboardKind,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        s: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        data: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        mime: Option<String>,
    },
    #[serde(rename = "paste")]
    Paste {
        #[serde(default)]
        kind: ClipboardKind,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        s: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        data: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        mime: Option<String>,
    },
}

impl InputEvent {
    /// Apply the receiver's clamps, or drop the event when the contract says it
    /// must be rejected rather than guessed at.
    pub fn normalized(self) -> Option<Self> {
        match self {
            Self::Move { x, y } => Some(Self::Move {
                x: clamp_unit(x),
                y: clamp_unit(y),
            }),
            Self::MoveRel { dx, dy } => Some(Self::MoveRel {
                dx: clamp_rel(dx),
                dy: clamp_rel(dy),
            }),
            Self::Button { b, d } => Some(Self::Button { b, d }),
            Self::Wheel { dy, dx } => Some(Self::Wheel {
                dy: clamp_rel(dy),
                dx: clamp_rel(dx),
            }),
            Self::Key { k, d } => {
                // The regex is the injection boundary; the name lookup is the
                // "unknown names are ignored, never executed" rule.
                if !valid_key_spec(&k) || parse_key_spec(&k).is_none() {
                    return None;
                }
                Some(Self::Key { k, d })
            }
            Self::Type { s } => {
                let s = truncate_utf8(s, MAX_TEXT_BYTES);
                if s.is_empty() {
                    None
                } else {
                    Some(Self::Type { s })
                }
            }
            Self::Release | Self::ClipboardGet => Some(self),
            Self::ClipboardSet {
                kind,
                s,
                data,
                mime,
            } => Some(Self::ClipboardSet {
                kind,
                s,
                data,
                mime,
            })
            .filter(|event| event.clipboard_is_valid()),
            Self::Paste {
                kind,
                s,
                data,
                mime,
            } => Some(Self::Paste {
                kind,
                s,
                data,
                mime,
            })
            .filter(|event| event.clipboard_is_valid()),
        }
    }

    fn clipboard_is_valid(&self) -> bool {
        let (kind, s, data, mime) = match self {
            Self::ClipboardSet {
                kind,
                s,
                data,
                mime,
            }
            | Self::Paste {
                kind,
                s,
                data,
                mime,
            } => (*kind, s, data, mime),
            _ => return true,
        };
        match kind {
            ClipboardKind::Text => s.as_deref().is_some_and(|text| !text.is_empty()),
            ClipboardKind::Image => {
                mime.as_deref().is_some_and(|mime| !mime.is_empty())
                    && data
                        .as_deref()
                        .is_some_and(|data| base64_decoded_len(data) <= MAX_IMAGE_BYTES)
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BatchError {
    Malformed,
    TooLarge,
    TooManyEvents,
    NotInput,
}

impl std::fmt::Display for BatchError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let message = match self {
            Self::Malformed => "input message is not JSON",
            Self::TooLarge => "input message is larger than 64 KiB",
            Self::TooManyEvents => "input batch has more than 300 events",
            Self::NotInput => "message is not an input batch",
        };
        f.write_str(message)
    }
}

impl std::error::Error for BatchError {}

/// Parse one `{"type":"input","events":[…]}` text frame.
///
/// The batch size is checked before any event is decoded, so an oversized
/// frame cannot make the agent do work proportional to its contents.
pub fn parse_batch(text: &str) -> Result<Vec<InputEvent>, BatchError> {
    if text.len() > MAX_INPUT_FRAME_BYTES {
        return Err(BatchError::TooLarge);
    }

    #[derive(Deserialize)]
    struct Envelope {
        #[serde(rename = "type")]
        kind: String,
        #[serde(default)]
        events: Vec<Value>,
    }

    let envelope: Envelope = serde_json::from_str(text).map_err(|_| BatchError::Malformed)?;
    if envelope.kind != "input" {
        return Err(BatchError::NotInput);
    }
    if envelope.events.len() > MAX_EVENTS {
        return Err(BatchError::TooManyEvents);
    }

    Ok(envelope
        .events
        .into_iter()
        .filter_map(|value| {
            serde_json::from_value::<InputEvent>(value)
                .ok()
                .and_then(InputEvent::normalized)
        })
        .collect())
}

fn clamp_unit(value: f64) -> f64 {
    if value.is_finite() {
        value.clamp(0.0, 1.0)
    } else {
        0.0
    }
}

fn clamp_rel(value: f64) -> f64 {
    if value.is_finite() {
        value.clamp(-MAX_REL, MAX_REL)
    } else {
        0.0
    }
}

fn truncate_utf8(mut text: String, max: usize) -> String {
    if text.len() <= max {
        return text;
    }
    let mut end = max;
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    text.truncate(end);
    text
}

/// Decoded length of a base64 string without pulling in a decoder: the batch
/// is only bounded here, the clipboard layer would do the actual decode.
fn base64_decoded_len(text: &str) -> usize {
    let padding = text.bytes().rev().take_while(|b| *b == b'=').count();
    (text.len() / 4) * 3 - padding.min(2)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frame_header_matches_the_conformance_vector() {
        assert_eq!(
            frame_header_hex(12.5, 2),
            "44 49 56 4D 00 00 00 00 00 00 29 40 02 00 00 00"
        );
    }

    #[test]
    fn frame_header_round_trips() {
        let header = encode_frame_header(12.5, 2);
        let (media, seq) = decode_frame_header(&header).expect("decode");
        assert_eq!(media, 12.5);
        assert_eq!(seq, 2);
    }

    #[test]
    fn frame_rejects_short_or_wrong_magic() {
        assert_eq!(decode_frame_header(&[0u8; 4]), Err(FrameError::TooShort));
        let mut header = encode_frame_header(1.0, 1);
        header[0] ^= 0xFF;
        assert!(matches!(
            decode_frame_header(&header),
            Err(FrameError::BadMagic(_))
        ));
    }

    #[test]
    fn frame_carries_the_jpeg_unchanged() {
        let jpeg = [0xFF, 0xD8, 0xFF, 0xE0, 0x00];
        let frame = build_frame(1.0, 7, &jpeg);
        assert_eq!(&frame[..FRAME_HEADER_LEN], &encode_frame_header(1.0, 7));
        assert_eq!(&frame[FRAME_HEADER_LEN..], &jpeg);
        assert!(looks_like_jpeg(&frame[FRAME_HEADER_LEN..]));
    }

    #[test]
    fn the_contract_sample_batch_parses() {
        let sample = r#"{"type":"input","events":[
          {"t":"move","x":0.5,"y":0.25},
          {"t":"button","b":"left","d":1},
          {"t":"button","b":"left","d":0},
          {"t":"type","s":"hello"},
          {"t":"key","k":"ctrl+v"}
        ]}"#;
        let events = parse_batch(sample).expect("parse");
        assert_eq!(events.len(), 5);
        assert_eq!(events[0], InputEvent::Move { x: 0.5, y: 0.25 });
        assert_eq!(
            events[1],
            InputEvent::Button {
                b: Button::Left,
                d: Flag(true)
            }
        );
        assert_eq!(events[3], InputEvent::Type { s: "hello".into() });
        assert_eq!(
            events[4],
            InputEvent::Key {
                k: "ctrl+v".into(),
                d: None
            }
        );
    }

    #[test]
    fn pointer_and_relative_values_are_clamped() {
        let events = parse_batch(
            r#"{"type":"input","events":[
              {"t":"move","x":-3,"y":9},
              {"t":"move_rel","dx":50000,"dy":-50000},
              {"t":"wheel","dy":9999,"dx":-9999}
            ]}"#,
        )
        .expect("parse");
        assert_eq!(events[0], InputEvent::Move { x: 0.0, y: 1.0 });
        assert_eq!(
            events[1],
            InputEvent::MoveRel {
                dx: MAX_REL,
                dy: -MAX_REL
            }
        );
        assert_eq!(
            events[2],
            InputEvent::Wheel {
                dy: MAX_REL,
                dx: -MAX_REL
            }
        );
    }

    #[test]
    fn non_finite_pointer_values_become_zero() {
        assert_eq!(clamp_unit(f64::NAN), 0.0);
        assert_eq!(clamp_unit(f64::INFINITY), 0.0);
        assert_eq!(clamp_unit(f64::NEG_INFINITY), 0.0);
        assert_eq!(clamp_rel(f64::NAN), 0.0);
    }

    #[test]
    fn a_bad_key_spec_or_unknown_name_is_dropped() {
        let events = parse_batch(
            r#"{"type":"input","events":[
              {"t":"key","k":"a b"},
              {"t":"key","k":"this_is_not_a_key"},
              {"t":"key","k":"ctrl+v"},
              {"t":"key","k":""}
            ]}"#,
        )
        .expect("parse");
        assert_eq!(events.len(), 1);
        assert_eq!(
            events[0],
            InputEvent::Key {
                k: "ctrl+v".into(),
                d: None
            }
        );
    }

    #[test]
    fn unknown_event_types_are_ignored() {
        let events = parse_batch(
            r#"{"type":"input","events":[
              {"t":"hover","x":0.5},
              {"t":"move","x":0.5,"y":0.5}
            ]}"#,
        )
        .expect("parse");
        assert_eq!(events.len(), 1);
    }

    #[test]
    fn text_is_truncated_to_4096_bytes_on_a_char_boundary() {
        let mut text = "a".repeat(MAX_TEXT_BYTES - 1);
        text.push('é');
        let batch = serde_json::json!({
            "type": "input",
            "events": [{"t": "type", "s": text}]
        })
        .to_string();
        let events = parse_batch(&batch).expect("parse");
        match &events[0] {
            InputEvent::Type { s } => {
                assert_eq!(s.len(), MAX_TEXT_BYTES - 1);
                assert!(s.is_char_boundary(s.len()));
            }
            other => panic!("expected type, got {other:?}"),
        }
    }

    #[test]
    fn a_batch_over_300_events_is_rejected() {
        let events: Vec<Value> = (0..=MAX_EVENTS)
            .map(|_| serde_json::json!({"t": "move", "x": 0.5, "y": 0.5}))
            .collect();
        let batch = serde_json::json!({"type": "input", "events": events}).to_string();
        assert_eq!(parse_batch(&batch), Err(BatchError::TooManyEvents));
    }

    #[test]
    fn an_oversized_frame_is_rejected_before_parsing() {
        let batch = "x".repeat(MAX_INPUT_FRAME_BYTES + 1);
        assert_eq!(parse_batch(&batch), Err(BatchError::TooLarge));
    }

    #[test]
    fn a_non_input_message_is_not_a_batch() {
        assert_eq!(
            parse_batch(r#"{"type":"ack","seq":2}"#),
            Err(BatchError::NotInput)
        );
        assert_eq!(parse_batch("not json"), Err(BatchError::Malformed));
    }

    #[test]
    fn the_wire_flag_accepts_numbers_and_booleans() {
        let events = parse_batch(
            r#"{"type":"input","events":[
              {"t":"button","b":"right","d":1},
              {"t":"button","b":"right","d":0},
              {"t":"button","b":"right","d":true},
              {"t":"button","b":"right","d":false}
            ]}"#,
        )
        .expect("parse");
        let flags: Vec<bool> = events
            .iter()
            .map(|event| match event {
                InputEvent::Button { d, .. } => d.0,
                other => panic!("expected button, got {other:?}"),
            })
            .collect();
        assert_eq!(flags, vec![true, false, true, false]);
    }

    #[test]
    fn clipboard_image_over_the_cap_is_dropped() {
        let data = "A".repeat(MAX_IMAGE_BYTES / 3 * 4 + 8);
        let event = InputEvent::ClipboardSet {
            kind: ClipboardKind::Image,
            s: None,
            data: Some(data),
            mime: Some("image/png".into()),
        };
        assert!(event.normalized().is_none());
    }

    #[test]
    fn hello_has_the_contract_shape() {
        let hello = Hello::new(
            AgentInfo {
                id: "a7f3".into(),
                name: "Dorinda-PC".into(),
                os: "windows".into(),
                arch: "x86_64".into(),
            },
            Screen::new(1920, 1080),
            15,
        );
        let json = serde_json::to_value(&hello).expect("serialize");
        assert_eq!(json["type"], "hello");
        assert_eq!(json["version"], 1);
        assert_eq!(json["agent"]["name"], "Dorinda-PC");
        assert_eq!(json["screen"]["w"], 1920);
        assert_eq!(json["screen"]["monitor"], 0);
        assert_eq!(json["fps"], 15);
        let caps = json["caps"].as_array().expect("caps");
        assert!(caps.iter().any(|cap| cap == "jpeg"), "caps: {caps:?}");
        assert!(caps.iter().any(|cap| cap == "input"), "caps: {caps:?}");
        assert!(
            caps.iter().any(|cap| cap == "clipboard"),
            "the conformance hello names the text clipboard: {caps:?}"
        );
        assert!(
            !caps.iter().any(|cap| cap == "clipboard_image"),
            "v1 is text-only: {caps:?}"
        );
        let back: Hello = serde_json::from_value(json).expect("round trip");
        assert_eq!(back, hello);
    }

    #[test]
    fn the_caps_name_only_what_the_build_can_service() {
        let with = caps(true);
        assert!(with.contains(&"jpeg".to_string()), "{with:?}");
        assert!(with.contains(&"input".to_string()), "{with:?}");
        assert!(with.contains(&"clipboard".to_string()), "{with:?}");

        let without = caps(false);
        assert!(without.contains(&"jpeg".to_string()), "{without:?}");
        assert!(!without.contains(&"clipboard".to_string()), "{without:?}");
    }

    #[test]
    fn the_platform_hello_names_only_what_this_host_can_service() {
        let hello = Hello::platform(
            AgentInfo {
                id: "a7f3".into(),
                name: "host".into(),
                os: "windows".into(),
                arch: "x86_64".into(),
            },
            Screen::new(1920, 1080),
            15,
        );
        assert_eq!(
            hello.caps.iter().any(|cap| cap == "clipboard"),
            cfg!(windows),
            "caps: {:?}",
            hello.caps
        );
    }

    #[test]
    fn welcome_reads_the_contract_shape() {
        let welcome: Welcome = serde_json::from_str(
            r#"{"type":"welcome","version":1,"session":"s-1","fps":15,"quality":75,"clipboard":true}"#,
        )
        .expect("parse");
        assert_eq!(welcome.kind, "welcome");
        assert_eq!(welcome.session, "s-1");
        assert!(welcome.clipboard);
    }
}

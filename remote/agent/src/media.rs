//! Two-way audio and webcam media for a live session.
//!
//! The wire form is deliberately small (protocol §4.2/§4.3):
//!
//! * Audio is 16 kHz mono signed-16-bit little-endian PCM, base64 in JSON:
//!   `{"type":"audio","channel":"to-agent"|"from-agent", ...}`. A viewer starts
//!   a direction with `action:"start"` and stops it with `action:"stop"`;
//!   chunks carry `rate`, `channels`, `format` and `pcm`.
//! * Camera frames are one logical `JRC1` message of kind 2. The payload is the
//!   13-byte `JCAM` header then one independent JPEG. Source 0 is the agent's
//!   camera, source 1 is the viewer's.
//!
//! The platform pieces live in [`crate::audio`] and [`crate::camera`]; this
//! module is the session policy and the pure codec, so it tests on any host.

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64;
use serde_json::{Value, json};

use crate::protocol::{
    AUDIO_CHANNELS, AUDIO_FORMAT, AUDIO_RATE, CAMERA_SOURCE_AGENT, build_camera, decode_camera,
};
use crate::{audio, camera};

/// A message the session must put on the wire.
#[derive(Debug, Clone, PartialEq)]
pub enum MediaOut {
    /// One JSON contract message.
    Json(Value),
    /// One complete `JCAM` camera message (kind 2).
    Camera(Vec<u8>),
}

/// Probe the microphone/speaker once; `hello` and the session share the answer.
pub fn audio_available() -> bool {
    static AVAILABLE: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *AVAILABLE.get_or_init(audio::available)
}

/// Probe the webcam once; a camera may be slow to open, so cache it.
pub fn camera_available() -> bool {
    static AVAILABLE: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *AVAILABLE.get_or_init(camera::available)
}

/// One PCM chunk as the contract's JSON.
pub fn audio_message(channel: &str, pcm: &[u8]) -> Value {
    json!({
        "type": "audio",
        "channel": channel,
        "rate": AUDIO_RATE,
        "channels": AUDIO_CHANNELS,
        "format": AUDIO_FORMAT,
        "pcm": BASE64.encode(pcm),
    })
}

/// Read one audio chunk's bytes. An absent, malformed or oversized `pcm` is
/// refused rather than played.
pub fn audio_pcm(value: &Value) -> Option<Vec<u8>> {
    let text = value.get("pcm")?.as_str()?;
    if text.len() > (crate::protocol::AUDIO_CHUNK_BYTES * 4 / 3) + 8 {
        return None;
    }
    let pcm = BASE64.decode(text).ok()?;
    if pcm.is_empty() || pcm.len() > crate::protocol::AUDIO_CHUNK_BYTES || pcm.len() % 2 != 0 {
        return None;
    }
    Some(pcm)
}

/// A screen frame is `JCAM` + JPEG; confirm the JPEG half too.
pub fn camera_jpeg(value: &[u8]) -> Option<&[u8]> {
    let message = decode_camera(value).ok()?;
    (message.source == CAMERA_SOURCE_AGENT
        && message.jpeg.len() >= 3
        && message.jpeg[0..3] == [0xFF, 0xD8, 0xFF])
    .then_some(message.jpeg)
}

/// Decode one viewer camera message to RGBA for the customer's preview.
/// Returns `(rgba, width, height)`; a frame that would not decode is dropped.
pub fn camera_preview(value: &[u8]) -> Option<(Vec<u8>, u32, u32)> {
    let message = decode_camera(value).ok()?;
    if message.jpeg.len() < 3 || message.jpeg[0..3] != [0xFF, 0xD8, 0xFF] {
        return None;
    }
    let mut decoder = jpeg_decoder::Decoder::new(std::io::Cursor::new(message.jpeg));
    let pixels = decoder.decode().ok()?;
    let info = decoder.info()?;
    let (w, h) = (info.width as usize, info.height as usize);
    if w == 0 || h == 0 || w * h * 4 > 64 * 1024 * 1024 {
        return None;
    }
    let mut rgba = match info.pixel_format {
        jpeg_decoder::PixelFormat::RGB24 => {
            let mut out = Vec::with_capacity(w * h * 4);
            for chunk in pixels.chunks_exact(3) {
                out.extend_from_slice(&[chunk[0], chunk[1], chunk[2], 255]);
            }
            out
        }
        jpeg_decoder::PixelFormat::L8 => {
            let mut out = Vec::with_capacity(w * h * 4);
            for &luma in &pixels {
                out.extend_from_slice(&[luma, luma, luma, 255]);
            }
            out
        }
        _ => return None,
    };
    if rgba.len() < w * h * 4 {
        return None;
    }
    rgba.truncate(w * h * 4);
    Some((rgba, w as u32, h as u32))
}

/// The session's media devices and the viewer's requested directions.
#[derive(Default)]
pub struct Media {
    player: Option<audio::Player>,
    recorder: Option<audio::Recorder>,
    camera: Option<camera::CameraHandle>,
    camera_seq: u32,
    /// The viewer asked to send its camera here and has not stopped it.
    preview: bool,
}

impl Media {
    pub fn new() -> Self {
        Self::default()
    }

    /// True when something must be polled (microphone or agent camera).
    pub fn active(&self) -> bool {
        self.recorder.is_some() || self.camera.is_some()
    }

    /// True while the agent's camera is running, so the room loop can select on
    /// its frame channel.
    pub fn camera_running(&self) -> bool {
        self.camera.is_some()
    }

    /// Whether the customer's indicator should show the viewer's camera.
    pub fn wants_preview(&self) -> bool {
        self.preview
    }

    /// Handle one `audio` or `camera` contract message. `allowed` is the
    /// customer's consent; `viewer_audio`/`viewer_camera` are what the viewer
    /// said it can service in `welcome`.
    pub fn command(
        &mut self,
        message: &Value,
        allowed: bool,
        viewer_audio: bool,
        viewer_camera: bool,
    ) -> Vec<MediaOut> {
        let channel = message.get("channel").and_then(Value::as_str).unwrap_or("");
        let action = message.get("action").and_then(Value::as_str).unwrap_or("");
        match message.get("type").and_then(Value::as_str).unwrap_or("") {
            "audio" => self.audio(channel, action, message, allowed, viewer_audio),
            "camera" => self.camera(channel, action, allowed, viewer_camera),
            _ => Vec::new(),
        }
    }

    fn audio(
        &mut self,
        channel: &str,
        action: &str,
        message: &Value,
        allowed: bool,
        viewer_audio: bool,
    ) -> Vec<MediaOut> {
        let unavailable = || {
            vec![MediaOut::Json(error(
                "unsupported",
                "audio is not available in this build",
            ))]
        };
        if !allowed || !viewer_audio || !audio_available() {
            return unavailable();
        }
        match (channel, action) {
            ("to-agent", "start") => {
                if self.player.is_none() {
                    match audio::Player::new() {
                        Ok(player) => self.player = Some(player),
                        Err(_) => return unavailable(),
                    }
                }
                Vec::new()
            }
            ("to-agent", "stop") => {
                if let Some(mut player) = self.player.take() {
                    player.stop();
                }
                Vec::new()
            }
            ("to-agent", _) => match (self.player.as_mut(), audio_pcm(message)) {
                (Some(player), Some(pcm)) => {
                    let _ = player.play(&pcm);
                    Vec::new()
                }
                _ => Vec::new(),
            },
            ("from-agent", "start") => {
                if self.recorder.is_none() {
                    match audio::Recorder::new() {
                        Ok(recorder) => self.recorder = Some(recorder),
                        Err(_) => return unavailable(),
                    }
                }
                Vec::new()
            }
            ("from-agent", "stop") => {
                if let Some(mut recorder) = self.recorder.take() {
                    recorder.stop();
                }
                Vec::new()
            }
            _ => Vec::new(),
        }
    }

    fn camera(
        &mut self,
        channel: &str,
        action: &str,
        allowed: bool,
        viewer_camera: bool,
    ) -> Vec<MediaOut> {
        let unavailable = || {
            vec![MediaOut::Json(error(
                "unsupported",
                "camera is not available in this build",
            ))]
        };
        match (channel, action) {
            ("from-agent", "start") => {
                if !allowed || !viewer_camera || !camera_available() {
                    return unavailable();
                }
                if self.camera.is_none() {
                    match camera::CameraHandle::start(10, 72) {
                        Ok(handle) => self.camera = Some(handle),
                        Err(message) => return vec![MediaOut::Json(error("internal", &message))],
                    }
                }
                Vec::new()
            }
            ("from-agent", "stop") => {
                if let Some(camera) = self.camera.take() {
                    camera.stop();
                }
                Vec::new()
            }
            ("to-agent", "start") => {
                if !allowed || !viewer_camera {
                    return unavailable();
                }
                self.preview = true;
                Vec::new()
            }
            ("to-agent", "stop") => {
                self.preview = false;
                Vec::new()
            }
            _ => Vec::new(),
        }
    }

    /// Poll the microphone and camera. Called from the session loop at most once
    /// per [`TICK`].
    pub fn tick(&mut self) -> Vec<MediaOut> {
        let mut out = Vec::new();
        if let Some(recorder) = self.recorder.as_mut() {
            for _ in 0..4 {
                match recorder.read() {
                    Some(chunk) if !chunk.is_empty() => {
                        out.push(MediaOut::Json(audio_message("from-agent", &chunk)));
                    }
                    Some(_) => {}
                    None => break,
                }
            }
        }
        if let Some(camera) = self.camera.as_mut() {
            for _ in 0..2 {
                match camera.frames().try_recv() {
                    Ok(frame) if !frame.jpeg.is_empty() => {
                        let message = build_camera(
                            CAMERA_SOURCE_AGENT,
                            self.camera_seq,
                            frame.width as u16,
                            frame.height as u16,
                            &frame.jpeg,
                        );
                        self.camera_seq = self.camera_seq.wrapping_add(1);
                        out.push(MediaOut::Camera(message));
                    }
                    Ok(_) => {}
                    Err(_) => break,
                }
            }
        }
        out
    }

    pub fn stop(&mut self) {
        if let Some(mut player) = self.player.take() {
            player.stop();
        }
        if let Some(mut recorder) = self.recorder.take() {
            recorder.stop();
        }
        if let Some(camera) = self.camera.take() {
            camera.stop();
        }
        self.preview = false;
    }
}

impl Drop for Media {
    fn drop(&mut self) {
        self.stop();
    }
}

pub fn error(code: &str, message: &str) -> Value {
    json!({"type": "error", "code": code, "message": message})
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::{CAMERA_MAGIC, CAMERA_SOURCE_VIEWER};

    #[test]
    fn audio_round_trips_through_base64() {
        let pcm = vec![0u8, 1, 2, 3, 250, 251];
        let message = audio_message("to-agent", &pcm);
        assert_eq!(message["rate"], AUDIO_RATE);
        assert_eq!(message["format"], "s16le");
        assert_eq!(audio_pcm(&message).as_deref(), Some(pcm.as_slice()));
    }

    #[test]
    fn malformed_or_oversized_audio_is_refused() {
        assert!(audio_pcm(&json!({"pcm": "%%%"})).is_none());
        assert!(audio_pcm(&json!({"pcm": ""})).is_none());
        assert!(audio_pcm(&json!({"pcm": BASE64.encode([1u8, 2, 3])})).is_none());
        assert!(audio_pcm(&json!({})).is_none());
    }

    #[test]
    fn a_camera_message_carries_its_source_and_jpeg() {
        let jpeg = [0xFFu8, 0xD8, 0xFF, 0x00, 0x11];
        let bytes = build_camera(CAMERA_SOURCE_AGENT, 7, 640, 480, &jpeg);
        let header = decode_camera(&bytes).expect("camera message");
        assert_eq!(header.source, CAMERA_SOURCE_AGENT);
        assert_eq!(header.seq, 7);
        assert_eq!((header.width, header.height), (640, 480));
        assert_eq!(header.jpeg, &jpeg);
        assert!(camera_jpeg(&bytes).is_some());
        assert_eq!(
            u32::from_le_bytes(bytes[0..4].try_into().unwrap()),
            CAMERA_MAGIC
        );
        assert_eq!(CAMERA_SOURCE_VIEWER, 1);
    }

    #[test]
    fn a_decode_failure_is_dropped_not_a_panic() {
        assert!(
            camera_preview(&build_camera(CAMERA_SOURCE_VIEWER, 1, 2, 2, b"not jpeg")).is_none()
        );
    }

    #[test]
    fn a_real_jpeg_becomes_rgba() {
        let mut jpeg = Vec::new();
        jpeg_encoder::Encoder::new(&mut jpeg, 75)
            .encode(
                &[0u8, 0, 0, 255, 255, 0, 0, 255],
                2,
                1,
                jpeg_encoder::ColorType::Rgba,
            )
            .expect("encode");
        let frame = build_camera(CAMERA_SOURCE_VIEWER, 1, 2, 1, &jpeg);
        let (rgba, w, h) = camera_preview(&frame).expect("preview");
        assert_eq!((w, h), (2, 1));
        assert_eq!(rgba.len(), 2 * 1 * 4);
    }
}

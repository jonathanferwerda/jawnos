//! HTML media element core for `jawn-web` (A7).
//!
//! `MediaElement` models the play/pause/seek/volume/playback-rate state
//! machine of `<audio>`/`<video>` and reports media events (`loadstart`,
//! `loadedmetadata`, `canplay`, `play`, `playing`, `pause`, `seeking`,
//! `seeked`, `timeupdate`, `ended`, `volumechange`, `ratechange`, `error`).
//! `MediaHub` keeps elements per page and exposes them through the
//! `__jawn_media_*` host functions and a synchronous `jawnosMedia` shim;
//! `jawnosVideo`/`jawnosAudio` expose the audio/video element shims over the
//! same seam and `MediaHub::present_to_sink` hands frames to a `MediaSink`
//! (with a recording fake sink) for the `jawn-video`/`jawn-audio` device
//! boundary.

use std::collections::BTreeMap;
use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard};

use crate::runtime::{JsError, JsRuntime, JsValue};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MediaKind {
    Audio,
    Video,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MediaState {
    Empty,
    Loading,
    Ready,
    Error,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MediaEvent {
    LoadStart,
    LoadedMetadata,
    CanPlay,
    Play,
    Playing,
    Pause,
    Seeking,
    Seeked,
    TimeUpdate,
    Ended,
    VolumeChange,
    RateChange,
    Error,
    LoadedData,
    DurationChange,
    CanPlayThrough,
    Waiting,
    Stalled,
    Suspend,
    Abort,
    Emptied,
    Progress,
}

impl MediaEvent {
    pub fn as_str(self) -> &'static str {
        match self {
            MediaEvent::LoadStart => "loadstart",
            MediaEvent::LoadedMetadata => "loadedmetadata",
            MediaEvent::CanPlay => "canplay",
            MediaEvent::Play => "play",
            MediaEvent::Playing => "playing",
            MediaEvent::Pause => "pause",
            MediaEvent::Seeking => "seeking",
            MediaEvent::Seeked => "seeked",
            MediaEvent::TimeUpdate => "timeupdate",
            MediaEvent::Ended => "ended",
            MediaEvent::VolumeChange => "volumechange",
            MediaEvent::RateChange => "ratechange",
            MediaEvent::Error => "error",
            MediaEvent::LoadedData => "loadeddata",
            MediaEvent::DurationChange => "durationchange",
            MediaEvent::CanPlayThrough => "canplaythrough",
            MediaEvent::Waiting => "waiting",
            MediaEvent::Stalled => "stalled",
            MediaEvent::Suspend => "suspend",
            MediaEvent::Abort => "abort",
            MediaEvent::Emptied => "emptied",
            MediaEvent::Progress => "progress",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum MediaError {
    UnknownTextTrack(u32),
    NotLoaded,
    Failed(String),
}

impl fmt::Display for MediaError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            MediaError::UnknownTextTrack(track) => write!(f, "unknown text track {track}"),
            MediaError::NotLoaded => f.write_str("media element has no loaded source"),
            MediaError::Failed(message) => write!(f, "media element failed: {message}"),
        }
    }
}

impl std::error::Error for MediaError {}

/// One frame handed from an element to the host media device sink.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SinkFrame {
    pub element_id: u32,
    pub kind: MediaKind,
    pub src: String,
    pub state: MediaState,
    pub time_ms: u64,
    pub duration_ms: u64,
    pub volume_percent: u8,
    pub muted: bool,
    pub paused: bool,
    pub ended: bool,
    pub playback_rate: i32,
    pub default_playback_rate: i32,
    pub codec: String,
}

/// Host seam for the `jawn-video`/`jawn-audio` device sink.
pub trait MediaSink {
    fn present(&mut self, frame: &SinkFrame);
}

/// A fake media sink that records every presented frame.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RecordingSink {
    pub frames: Vec<SinkFrame>,
}

impl RecordingSink {
    pub fn new() -> RecordingSink {
        RecordingSink::default()
    }

    pub fn frames(&self) -> &[SinkFrame] {
        &self.frames
    }
}

impl MediaSink for RecordingSink {
    fn present(&mut self, frame: &SinkFrame) {
        self.frames.push(frame.clone());
    }
}

/// `<track>` kind for a media text track.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TextTrackKind {
    Subtitles,
    Captions,
    Descriptions,
    Chapters,
    Metadata,
}

impl TextTrackKind {
    pub fn as_str(self) -> &'static str {
        match self {
            TextTrackKind::Subtitles => "subtitles",
            TextTrackKind::Captions => "captions",
            TextTrackKind::Descriptions => "descriptions",
            TextTrackKind::Chapters => "chapters",
            TextTrackKind::Metadata => "metadata",
        }
    }

    fn parse(name: &str) -> Option<TextTrackKind> {
        Some(match name.trim().to_ascii_lowercase().as_str() {
            "subtitles" | "subtitle" => TextTrackKind::Subtitles,
            "captions" => TextTrackKind::Captions,
            "descriptions" => TextTrackKind::Descriptions,
            "chapters" => TextTrackKind::Chapters,
            "metadata" => TextTrackKind::Metadata,
            _ => return None,
        })
    }
}

/// Visibility mode for a media text track.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TextTrackMode {
    Disabled,
    Hidden,
    Showing,
}

impl TextTrackMode {
    pub fn as_str(self) -> &'static str {
        match self {
            TextTrackMode::Disabled => "disabled",
            TextTrackMode::Hidden => "hidden",
            TextTrackMode::Showing => "showing",
        }
    }

    fn parse(name: &str) -> Option<TextTrackMode> {
        Some(match name.trim().to_ascii_lowercase().as_str() {
            "disabled" => TextTrackMode::Disabled,
            "hidden" => TextTrackMode::Hidden,
            "showing" => TextTrackMode::Showing,
            _ => return None,
        })
    }
}

/// One timed cue in a media text track (millisecond times).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TextTrackCue {
    pub id: u32,
    pub start_ms: u64,
    pub end_ms: u64,
    pub text: String,
}

/// A `<track>`-style subtitle/caption/metadata track.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TextTrack {
    pub id: u32,
    pub kind: TextTrackKind,
    pub label: String,
    pub language: String,
    pub mode: TextTrackMode,
    pub cues: Vec<TextTrackCue>,
}

/// Kind of track reported by a media probe.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DecodedTrackKind {
    Audio,
    Video,
}

impl DecodedTrackKind {
    pub fn as_str(self) -> &'static str {
        match self {
            DecodedTrackKind::Audio => "audio",
            DecodedTrackKind::Video => "video",
        }
    }
}

/// One track discovered by a media decoder probe.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MediaTrackInfo {
    pub id: u32,
    pub kind: DecodedTrackKind,
    pub codec: String,
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub sample_rate: Option<u32>,
    pub channels: Option<u16>,
}

/// Container and track facts returned by a media decoder probe.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MediaProbe {
    pub container: String,
    pub duration_ms: u64,
    pub tracks: Vec<MediaTrackInfo>,
}

/// One decoded RGBA video frame handed over the `jawn-video` seam.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MediaFrame {
    pub width: u32,
    pub height: u32,
    pub time_ms: u64,
    /// Row-major RGBA bytes (`width * height * 4`).
    pub pixels: Vec<u8>,
}

/// Cap on a decoded video frame buffer.
pub const MAX_MEDIA_FRAME_PIXELS: usize = 2_000_000;

/// Host seam for native media probing and video frame decoding.
pub trait MediaDecoder {
    fn probe(
        &self,
        src: &str,
        kind: MediaKind,
        duration_ms: u64,
    ) -> Result<MediaProbe, MediaError>;

    fn frame(
        &self,
        src: &str,
        time_ms: u64,
        width: u32,
        height: u32,
    ) -> Result<MediaFrame, MediaError>;
}

/// The built-in seam decoder: container/codec facts from the URL and a
/// deterministic RGBA frame pattern until `jawn-video` replaces it.
pub struct SeamMediaDecoder;

impl SeamMediaDecoder {
    fn container(src: &str) -> &'static str {
        let path = src.split(['?', '#']).next().unwrap_or(src);
        let extension = path
            .rsplit_once('.')
            .map(|(_, extension)| extension.to_ascii_lowercase());
        match extension.as_deref() {
            Some("mp4") | Some("m4v") | Some("mov") => "mp4",
            Some("webm") | Some("mkv") => "webm",
            Some("mp3") => "mp3",
            Some("wav") => "wav",
            Some("ogg") | Some("oga") | Some("ogv") => "ogg",
            Some("m4a") => "m4a",
            _ => "unknown",
        }
    }
}

impl MediaDecoder for SeamMediaDecoder {
    fn probe(
        &self,
        src: &str,
        kind: MediaKind,
        duration_ms: u64,
    ) -> Result<MediaProbe, MediaError> {
        let container = Self::container(src).to_string();
        let (video_codec, audio_codec) = match container.as_str() {
            "mp4" | "m4a" => ("avc1", "mp4a"),
            "webm" => ("vp9", "opus"),
            "ogg" => ("theora", "vorbis"),
            "mp3" => ("", "mp3"),
            "wav" => ("", "pcm"),
            _ => ("", ""),
        };
        let mut tracks = Vec::new();
        if kind == MediaKind::Video {
            tracks.push(MediaTrackInfo {
                id: 1,
                kind: DecodedTrackKind::Video,
                codec: video_codec.to_string(),
                width: Some(640),
                height: Some(480),
                sample_rate: None,
                channels: None,
            });
        }
        tracks.push(MediaTrackInfo {
            id: if kind == MediaKind::Video { 2 } else { 1 },
            kind: DecodedTrackKind::Audio,
            codec: audio_codec.to_string(),
            width: None,
            height: None,
            sample_rate: Some(48_000),
            channels: Some(2),
        });
        Ok(MediaProbe {
            container,
            duration_ms,
            tracks,
        })
    }

    fn frame(
        &self,
        _src: &str,
        time_ms: u64,
        width: u32,
        height: u32,
    ) -> Result<MediaFrame, MediaError> {
        if width == 0 || height == 0 {
            return Err(MediaError::Failed(
                "video frame dimensions must be positive".to_string(),
            ));
        }
        if (width as usize).saturating_mul(height as usize) > MAX_MEDIA_FRAME_PIXELS {
            return Err(MediaError::Failed(format!(
                "video frame {width}x{height} exceeds the {MAX_MEDIA_FRAME_PIXELS}-pixel cap"
            )));
        }
        let mut pixels = Vec::with_capacity(width as usize * height as usize * 4);
        for y in 0..height {
            for x in 0..width {
                let r = (x * 255 / width) as u8;
                let g = (y * 255 / height) as u8;
                let b = ((time_ms / 10 + x as u64 + y as u64) & 0xff) as u8;
                pixels.extend_from_slice(&[r, g, b, 255]);
            }
        }
        Ok(MediaFrame {
            width,
            height,
            time_ms,
            pixels,
        })
    }
}

/// One `<audio>`/`<video>` element's playback state.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MediaElement {
    pub kind: MediaKind,
    pub src: String,
    pub state: MediaState,
    pub duration_ms: u64,
    pub current_time_ms: u64,
    pub paused: bool,
    pub ended: bool,
    /// Volume in percent (`0..=100`).
    pub volume_percent: u8,
    pub muted: bool,
    /// Playback rate in hundredths (`100` = 1.0, clamped to `25..=400`).
    pub playback_rate: i32,
    /// When true, playback restarts at the end instead of ending.
    pub loop_playback: bool,
    /// Default playback rate in hundredths (`100` = 1.0).
    pub default_playback_rate: i32,
    pub error: Option<String>,
    pub text_tracks: Vec<TextTrack>,
    next_text_track: u32,
    next_cue: u32,
}

impl MediaElement {
    pub fn new(kind: MediaKind) -> MediaElement {
        MediaElement {
            kind,
            src: String::new(),
            state: MediaState::Empty,
            duration_ms: 0,
            current_time_ms: 0,
            paused: true,
            ended: false,
            volume_percent: 100,
            muted: false,
            playback_rate: 100,
            loop_playback: false,
            default_playback_rate: 100,
            error: None,
            text_tracks: Vec::new(),
            next_text_track: 1,
            next_cue: 1,
        }
    }

    /// Load `src` with a known duration.
    pub fn load(&mut self, src: &str, duration_ms: u64) -> Vec<MediaEvent> {
        self.src = src.to_string();
        self.current_time_ms = 0;
        self.ended = false;
        self.paused = true;
        self.error = None;
        let mut events = vec![MediaEvent::LoadStart];
        if src.trim().is_empty() || duration_ms == 0 {
            self.state = MediaState::Error;
            self.duration_ms = 0;
            self.error = Some("empty media source or duration".to_string());
            events.push(MediaEvent::Error);
            return events;
        }
        self.state = MediaState::Ready;
        self.duration_ms = duration_ms;
        events.push(MediaEvent::LoadedMetadata);
        events.push(MediaEvent::LoadedData);
        events.push(MediaEvent::DurationChange);
        events.push(MediaEvent::CanPlay);
        events.push(MediaEvent::CanPlayThrough);
        events
    }

    pub fn play(&mut self) -> Result<Vec<MediaEvent>, MediaError> {
        match self.state {
            MediaState::Empty => return Err(MediaError::NotLoaded),
            MediaState::Error => {
                return Err(MediaError::Failed(
                    self.error
                        .clone()
                        .unwrap_or_else(|| "media error".to_string()),
                ))
            }
            MediaState::Loading | MediaState::Ready => {}
        }
        if self.ended {
            self.current_time_ms = 0;
            self.ended = false;
        }
        self.paused = false;
        Ok(vec![MediaEvent::Play, MediaEvent::Playing])
    }

    pub fn pause(&mut self) -> Vec<MediaEvent> {
        if self.paused {
            return Vec::new();
        }
        self.paused = true;
        vec![MediaEvent::Pause]
    }

    /// Abort an in-flight load and empty the element.
    pub fn abort(&mut self) -> Vec<MediaEvent> {
        self.paused = true;
        self.ended = false;
        self.current_time_ms = 0;
        self.src.clear();
        self.state = MediaState::Empty;
        vec![MediaEvent::Abort, MediaEvent::Emptied]
    }

    /// Suspend background loading; playback state is unchanged.
    pub fn suspend(&mut self) -> Vec<MediaEvent> {
        vec![MediaEvent::Suspend]
    }

    /// Seek to `time_ms` (clamped to the duration).
    pub fn seek(&mut self, time_ms: u64) -> Vec<MediaEvent> {
        self.current_time_ms = time_ms.min(self.duration_ms);
        self.ended = false;
        vec![MediaEvent::Seeking, MediaEvent::TimeUpdate, MediaEvent::Seeked]
    }

    /// Advance playback by `delta_ms` wall-clock milliseconds.
    pub fn advance(&mut self, delta_ms: u64) -> Vec<MediaEvent> {
        if self.paused || self.state != MediaState::Ready || self.ended {
            return Vec::new();
        }
        let scaled = (delta_ms as u128 * self.playback_rate.max(0) as u128 / 100) as u64;
        let advanced = self.current_time_ms.saturating_add(scaled);
        let mut events = vec![MediaEvent::TimeUpdate];
        if advanced >= self.duration_ms {
            if self.loop_playback && self.duration_ms > 0 {
                // Looping: wrap within the duration and keep playing, no Ended.
                self.current_time_ms = advanced % self.duration_ms;
            } else {
                self.current_time_ms = self.duration_ms;
                self.ended = true;
                self.paused = true;
                events.push(MediaEvent::Ended);
            }
        } else {
            self.current_time_ms = advanced;
        }
        events
    }

    pub fn set_volume_percent(&mut self, percent: i32) -> Vec<MediaEvent> {
        let clamped = percent.clamp(0, 100) as u8;
        if clamped == self.volume_percent {
            return Vec::new();
        }
        self.volume_percent = clamped;
        vec![MediaEvent::VolumeChange]
    }

    pub fn set_muted(&mut self, muted: bool) -> Vec<MediaEvent> {
        if muted == self.muted {
            return Vec::new();
        }
        self.muted = muted;
        vec![MediaEvent::VolumeChange]
    }

    pub fn set_playback_rate(&mut self, rate_hundredths: i32) -> Vec<MediaEvent> {
        let clamped = rate_hundredths.clamp(25, 400);
        if clamped == self.playback_rate {
            return Vec::new();
        }
        self.playback_rate = clamped;
        vec![MediaEvent::RateChange]
    }

    pub fn set_loop(&mut self, looping: bool) -> Vec<MediaEvent> {
        // The `loop` IDL attribute fires no media event; store the flag.
        self.loop_playback = looping;
        Vec::new()
    }

    pub fn is_looping(&self) -> bool {
        self.loop_playback
    }

    pub fn set_default_playback_rate(&mut self, rate_hundredths: i32) -> Vec<MediaEvent> {
        let clamped = rate_hundredths.clamp(25, 400);
        if clamped == self.default_playback_rate {
            return Vec::new();
        }
        self.default_playback_rate = clamped;
        vec![MediaEvent::RateChange]
    }

    pub fn default_playback_rate(&self) -> i32 {
        self.default_playback_rate
    }

    /// Add a text track and return its id.
    pub fn add_text_track(
        &mut self,
        kind: TextTrackKind,
        label: &str,
        language: &str,
    ) -> u32 {
        let id = self.next_text_track.max(1);
        self.next_text_track = id.wrapping_add(1).max(1);
        self.text_tracks.push(TextTrack {
            id,
            kind,
            label: label.to_string(),
            language: language.to_string(),
            mode: TextTrackMode::Showing,
            cues: Vec::new(),
        });
        id
    }

    /// Add a timed cue to a track and return the cue id.
    pub fn add_cue(
        &mut self,
        track_id: u32,
        start_ms: u64,
        end_ms: u64,
        text: &str,
    ) -> Result<u32, MediaError> {
        if end_ms < start_ms {
            return Err(MediaError::Failed(
                "cue end precedes start".to_string(),
            ));
        }
        if text.trim().is_empty() {
            return Err(MediaError::Failed("cue text is empty".to_string()));
        }
        let track = self
            .text_tracks
            .iter_mut()
            .find(|track| track.id == track_id)
            .ok_or(MediaError::UnknownTextTrack(track_id))?;
        let id = self.next_cue.max(1);
        self.next_cue = id.wrapping_add(1).max(1);
        track.cues.push(TextTrackCue {
            id,
            start_ms,
            end_ms,
            text: text.to_string(),
        });
        Ok(id)
    }

    pub fn set_text_track_mode(&mut self, track_id: u32, mode: TextTrackMode) -> bool {
        match self.text_tracks.iter_mut().find(|track| track.id == track_id) {
            Some(track) => {
                track.mode = mode;
                true
            }
            None => false,
        }
    }

    pub fn remove_cue(&mut self, track_id: u32, cue_id: u32) -> bool {
        match self.text_tracks.iter_mut().find(|track| track.id == track_id) {
            Some(track) => {
                let before = track.cues.len();
                track.cues.retain(|cue| cue.id != cue_id);
                track.cues.len() < before
            }
            None => false,
        }
    }

    /// Cues active at `time_ms` in one track, or every track when `track_id`
    /// is `None`; disabled tracks contribute no cues.
    pub fn active_cues(&self, track_id: Option<u32>, time_ms: u64) -> Vec<TextTrackCue> {
        let mut out = Vec::new();
        for track in &self.text_tracks {
            if track.mode == TextTrackMode::Disabled {
                continue;
            }
            if let Some(wanted) = track_id {
                if track.id != wanted {
                    continue;
                }
            }
            for cue in &track.cues {
                if cue.start_ms <= time_ms && time_ms < cue.end_ms {
                    out.push(cue.clone());
                }
            }
        }
        out
    }

    /// Probe the loaded source's container and tracks.
    pub fn probe(&self) -> Result<MediaProbe, MediaError> {
        self.probe_with(&SeamMediaDecoder)
    }

    pub fn probe_with(&self, decoder: &dyn MediaDecoder) -> Result<MediaProbe, MediaError> {
        match self.state {
            MediaState::Empty => return Err(MediaError::NotLoaded),
            MediaState::Error => {
                return Err(MediaError::Failed(
                    self.error
                        .clone()
                        .unwrap_or_else(|| "media error".to_string()),
                ))
            }
            MediaState::Loading | MediaState::Ready => {}
        }
        decoder.probe(&self.src, self.kind, self.duration_ms)
    }

    /// Decode a video frame at `time_ms` through the seam decoder.
    pub fn video_frame(
        &self,
        width: u32,
        height: u32,
        time_ms: u64,
    ) -> Result<MediaFrame, MediaError> {
        self.video_frame_with(&SeamMediaDecoder, width, height, time_ms)
    }

    pub fn video_frame_with(
        &self,
        decoder: &dyn MediaDecoder,
        width: u32,
        height: u32,
        time_ms: u64,
    ) -> Result<MediaFrame, MediaError> {
        match self.state {
            MediaState::Empty => return Err(MediaError::NotLoaded),
            MediaState::Error => {
                return Err(MediaError::Failed(
                    self.error
                        .clone()
                        .unwrap_or_else(|| "media error".to_string()),
                ))
            }
            MediaState::Loading | MediaState::Ready => {}
        }
        if self.kind != MediaKind::Video {
            return Err(MediaError::Failed(
                "audio element has no video frame".to_string(),
            ));
        }
        decoder.frame(&self.src, time_ms, width, height)
    }

    /// Decode a video frame at the element's current playback time.
    pub fn video_frame_now(&self, width: u32, height: u32) -> Result<MediaFrame, MediaError> {
        self.video_frame(width, height, self.current_time_ms)
    }

    /// The codec the seam decoder reports for this element's kind.
    pub fn codec(&self) -> String {
        match self.probe() {
            Ok(probe) => probe
                .tracks
                .iter()
                .find(|track| {
                    matches!(
                        (track.kind, self.kind),
                        (DecodedTrackKind::Video, MediaKind::Video)
                            | (DecodedTrackKind::Audio, MediaKind::Audio)
                    )
                })
                .or_else(|| probe.tracks.first())
                .map(|track| track.codec.clone())
                .unwrap_or_default(),
            Err(_) => String::new(),
        }
    }

    /// The frame this element would hand to the media device sink.
    pub fn sink_frame(&self, element_id: u32) -> SinkFrame {
        SinkFrame {
            element_id,
            kind: self.kind,
            src: self.src.clone(),
            state: self.state,
            time_ms: self.current_time_ms,
            duration_ms: self.duration_ms,
            volume_percent: self.volume_percent,
            muted: self.muted,
            paused: self.paused,
            ended: self.ended,
            playback_rate: self.playback_rate,
            default_playback_rate: self.default_playback_rate,
            codec: self.codec(),
        }
    }
}

#[derive(Debug, Default)]
struct MediaHubState {
    next_id: u32,
    elements: BTreeMap<u32, MediaElement>,
    presented: usize,
    last_frame: Option<SinkFrame>,
}

/// Bytes of appended media that the shim counts as one second of buffered
/// time. A real demuxer belongs to the decoder seam; this keeps
/// `SourceBuffer.buffered` ranges deterministic and testable.
pub const SOURCE_BUFFER_BYTES_PER_SECOND: f64 = 1000.0;
/// Largest accepted byte count across one source buffer's appends.
pub const MAX_SOURCE_BUFFER_BYTES: usize = 64 * 1024 * 1024;
/// Most disjoint ranges one source buffer keeps before appends are refused.
pub const MAX_SOURCE_BUFFER_RANGES: usize = 64;
/// Most source buffers one MediaSource holds.
pub const MAX_SOURCE_BUFFERS: usize = 16;

#[derive(Clone, Debug, PartialEq)]
pub struct SourceBuffer {
    id: u32,
    mime: String,
    mode: String,
    bytes: usize,
    ranges: Vec<(f64, f64)>,
}

impl SourceBuffer {
    pub fn id(&self) -> u32 {
        self.id
    }

    pub fn mime_type(&self) -> &str {
        &self.mime
    }

    pub fn mode(&self) -> &str {
        &self.mode
    }

    pub fn byte_count(&self) -> usize {
        self.bytes
    }

    pub fn updating(&self) -> bool {
        false
    }

    pub fn buffered(&self) -> &[(f64, f64)] {
        &self.ranges
    }

    fn append(&mut self, byte_count: usize) -> Result<(), String> {
        let next_total = self.bytes.saturating_add(byte_count);
        if next_total > MAX_SOURCE_BUFFER_BYTES {
            return Err(format!(
                "source buffer exceeds the {MAX_SOURCE_BUFFER_BYTES}-byte cap"
            ));
        }
        if byte_count == 0 {
            return Ok(());
        }
        let start = self.ranges.last().map(|(_, end)| *end).unwrap_or(0.0);
        let end = start + byte_count as f64 / SOURCE_BUFFER_BYTES_PER_SECOND;
        merge_source_range(&mut self.ranges, start, end, MAX_SOURCE_BUFFER_RANGES)?;
        self.bytes = next_total;
        Ok(())
    }

    fn remove_range(&mut self, start: f64, end: f64) -> Result<(), String> {
        if !start.is_finite() || !end.is_finite() || start < 0.0 || end < start {
            return Err("source buffer range is invalid".to_string());
        }
        subtract_source_range(&mut self.ranges, start, end);
        Ok(())
    }

    fn abort(&mut self) {
        self.ranges.clear();
        self.bytes = 0;
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct MediaSource {
    id: u32,
    duration: Option<f64>,
    ready_state: String,
    end_error: Option<String>,
    next_buffer: u32,
    source_buffers: Vec<SourceBuffer>,
}

impl MediaSource {
    pub fn new(id: u32) -> MediaSource {
        MediaSource {
            id,
            duration: None,
            ready_state: "closed".to_string(),
            end_error: None,
            next_buffer: 1,
            source_buffers: Vec::new(),
        }
    }

    pub fn id(&self) -> u32 {
        self.id
    }

    pub fn duration(&self) -> Option<f64> {
        self.duration
    }

    pub fn ready_state(&self) -> &str {
        &self.ready_state
    }

    pub fn end_error(&self) -> Option<&str> {
        self.end_error.as_deref()
    }

    pub fn source_buffer_count(&self) -> usize {
        self.source_buffers.len()
    }

    pub fn source_buffer(&self, id: u32) -> Option<&SourceBuffer> {
        self.source_buffers.iter().find(|buffer| buffer.id == id)
    }

    fn source_buffer_mut(&mut self, id: u32) -> Option<&mut SourceBuffer> {
        self.source_buffers
            .iter_mut()
            .find(|buffer| buffer.id == id)
    }

    pub fn set_duration(&mut self, seconds: f64) -> bool {
        if !seconds.is_finite() || seconds < 0.0 {
            return false;
        }
        self.duration = Some(seconds);
        true
    }

    pub fn add_source_buffer(&mut self, mime: &str) -> Result<u32, String> {
        if self.ready_state == "ended" {
            return Err("media source has ended".to_string());
        }
        let mime = mime.trim();
        if mime.is_empty() {
            return Err("source buffer MIME type is empty".to_string());
        }
        if self.source_buffers.len() >= MAX_SOURCE_BUFFERS {
            return Err(format!(
                "media source exceeds the {MAX_SOURCE_BUFFERS}-source-buffer cap"
            ));
        }
        let id = self.next_buffer.max(1);
        self.next_buffer = id.wrapping_add(1).max(1);
        self.source_buffers.push(SourceBuffer {
            id,
            mime: mime.to_string(),
            mode: "segments".to_string(),
            bytes: 0,
            ranges: Vec::new(),
        });
        if self.ready_state == "closed" {
            self.ready_state = "open".to_string();
        }
        Ok(id)
    }

    pub fn remove_source_buffer(&mut self, id: u32) -> bool {
        let before = self.source_buffers.len();
        self.source_buffers.retain(|buffer| buffer.id != id);
        self.source_buffers.len() != before
    }

    pub fn end_of_stream(&mut self) -> bool {
        if self.ready_state != "open" {
            return false;
        }
        self.ready_state = "ended".to_string();
        true
    }

    pub fn end_of_stream_with_error(&mut self, error: &str) -> bool {
        if self.ready_state != "open" || !matches!(error, "network" | "decode") {
            return false;
        }
        self.ready_state = "closed".to_string();
        self.end_error = Some(error.to_string());
        true
    }

    pub fn append_buffer(&mut self, id: u32, byte_count: usize) -> Result<(), String> {
        if self.ready_state == "ended" {
            return Err("media source has ended".to_string());
        }
        let buffer = self
            .source_buffer_mut(id)
            .ok_or_else(|| format!("unknown source buffer {id}"))?;
        buffer.append(byte_count)
    }

    pub fn remove_buffer_range(
        &mut self,
        id: u32,
        start: f64,
        end: f64,
    ) -> Result<(), String> {
        let buffer = self
            .source_buffer_mut(id)
            .ok_or_else(|| format!("unknown source buffer {id}"))?;
        buffer.remove_range(start, end)
    }

    pub fn abort_buffer(&mut self, id: u32) -> bool {
        match self.source_buffer_mut(id) {
            Some(buffer) => {
                buffer.abort();
                true
            }
            None => false,
        }
    }

    pub fn set_source_buffer_mode(&mut self, id: u32, mode: &str) -> bool {
        if !matches!(mode, "segments" | "sequence") {
            return false;
        }
        match self.source_buffer_mut(id) {
            Some(buffer) => {
                buffer.mode = mode.to_string();
                true
            }
            None => false,
        }
    }

    pub fn buffered(&self, id: u32) -> Option<&[(f64, f64)]> {
        self.source_buffer(id).map(|buffer| buffer.buffered())
    }
}

fn merge_source_range(
    ranges: &mut Vec<(f64, f64)>,
    start: f64,
    end: f64,
    cap: usize,
) -> Result<(), String> {
    if !start.is_finite() || !end.is_finite() || start < 0.0 || end < start {
        return Err("source buffer range is invalid".to_string());
    }
    if end == start {
        return Ok(());
    }
    let mut combined = ranges.clone();
    combined.push((start, end));
    combined.sort_by(|a, b| a.0.partial_cmp(&b.0).unwrap_or(std::cmp::Ordering::Equal));
    let mut merged: Vec<(f64, f64)> = Vec::with_capacity(combined.len());
    for (s, e) in combined {
        if let Some(last) = merged.last_mut() {
            if s <= last.1 + 1e-9 {
                if e > last.1 {
                    last.1 = e;
                }
                continue;
            }
        }
        merged.push((s, e));
    }
    if merged.len() > cap {
        return Err("source buffer has too many buffered ranges".to_string());
    }
    *ranges = merged;
    Ok(())
}

fn subtract_source_range(ranges: &mut Vec<(f64, f64)>, start: f64, end: f64) {
    if end <= start {
        return;
    }
    let mut kept = Vec::with_capacity(ranges.len() + 1);
    for (s, e) in ranges.iter().copied() {
        if end <= s || start >= e {
            kept.push((s, e));
            continue;
        }
        if start > s {
            kept.push((s, start));
        }
        if end < e {
            kept.push((end, e));
        }
    }
    *ranges = kept;
}

fn source_ranges_json(ranges: &[(f64, f64)]) -> String {
    let parts: Vec<String> = ranges
        .iter()
        .map(|(start, end)| format!("[{start},{end}]"))
        .collect();
    format!("[{}]", parts.join(","))
}

fn source_buffer_json(buffer: &SourceBuffer) -> String {
    format!(
        "{{\"mimeType\":\"{}\",\"mode\":\"{}\",\"bytes\":{},\"updating\":{},\"buffered\":{}}}",
        buffer.mime.replace('"', "\\\""),
        buffer.mode,
        buffer.bytes,
        buffer.updating(),
        source_ranges_json(buffer.buffered())
    )
}

#[derive(Debug, Default)]
struct MediaSourceHubState {
    next_id: u32,
    sources: BTreeMap<u32, MediaSource>,
}

/// Per-page MediaSource/SourceBuffer shim state; clones share the same state.
#[derive(Clone, Debug, Default)]
pub struct MediaSourceHub {
    inner: Arc<Mutex<MediaSourceHubState>>,
}

impl MediaSourceHub {
    pub fn new() -> MediaSourceHub {
        MediaSourceHub::default()
    }

    fn lock(&self) -> MutexGuard<'_, MediaSourceHubState> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    pub fn create(&self) -> u32 {
        let mut state = self.lock();
        let id = state.next_id.max(1);
        state.next_id = id.wrapping_add(1).max(1);
        state.sources.insert(id, MediaSource::new(id));
        id
    }

    pub fn source(&self, id: u32) -> Option<MediaSource> {
        self.lock().sources.get(&id).cloned()
    }

    pub fn remove(&self, id: u32) -> bool {
        self.lock().sources.remove(&id).is_some()
    }

    fn with_source<F, R>(&self, id: u32, f: F) -> Result<R, String>
    where
        F: FnOnce(&mut MediaSource) -> R,
    {
        let mut state = self.lock();
        let source = state
            .sources
            .get_mut(&id)
            .ok_or_else(|| format!("unknown media source {id}"))?;
        Ok(f(source))
    }

    pub fn duration(&self, id: u32) -> Option<f64> {
        self.source(id).and_then(|source| source.duration())
    }

    pub fn set_duration(&self, id: u32, seconds: f64) -> bool {
        self.with_source(id, |source| source.set_duration(seconds))
            .unwrap_or(false)
    }

    pub fn ready_state(&self, id: u32) -> Option<String> {
        self.source(id)
            .map(|source| source.ready_state().to_string())
    }

    pub fn add_source_buffer(&self, id: u32, mime: &str) -> Result<u32, String> {
        self.with_source(id, |source| source.add_source_buffer(mime))?
    }

    pub fn remove_source_buffer(&self, id: u32, buffer: u32) -> bool {
        self.with_source(id, |source| source.remove_source_buffer(buffer))
            .unwrap_or(false)
    }

    pub fn end_of_stream(&self, id: u32, error: Option<&str>) -> bool {
        self.with_source(id, |source| match error {
            None => source.end_of_stream(),
            Some(name) => source.end_of_stream_with_error(name),
        })
        .unwrap_or(false)
    }

    pub fn append_buffer(&self, id: u32, buffer: u32, byte_count: usize) -> Result<(), String> {
        self.with_source(id, |source| {
            source.append_buffer(buffer, byte_count)
        })?
    }

    pub fn remove_buffer_range(
        &self,
        id: u32,
        buffer: u32,
        start: f64,
        end: f64,
    ) -> Result<(), String> {
        self.with_source(id, |source| {
            source.remove_buffer_range(buffer, start, end)
        })?
    }

    pub fn abort_buffer(&self, id: u32, buffer: u32) -> bool {
        self.with_source(id, |source| source.abort_buffer(buffer))
            .unwrap_or(false)
    }

    pub fn set_source_buffer_mode(&self, id: u32, buffer: u32, mode: &str) -> bool {
        self.with_source(id, |source| source.set_source_buffer_mode(buffer, mode))
            .unwrap_or(false)
    }

    pub fn buffered(&self, id: u32, buffer: u32) -> Option<String> {
        self.source(id)
            .and_then(|source| source.buffered(buffer).map(source_ranges_json))
    }

    pub fn source_buffer_json(&self, id: u32, buffer: u32) -> Option<String> {
        self.source(id).and_then(|source| {
            source
                .source_buffer(buffer)
                .map(source_buffer_json)
        })
    }
}

/// Per-page media elements; clones share the same state.
#[derive(Clone, Debug, Default)]
pub struct MediaHub {
    inner: Arc<Mutex<MediaHubState>>,
}

impl MediaHub {
    pub fn new() -> MediaHub {
        MediaHub::default()
    }

    fn lock(&self) -> MutexGuard<'_, MediaHubState> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    pub fn create(&self, kind: MediaKind) -> u32 {
        let mut state = self.lock();
        let id = state.next_id.max(1);
        state.next_id = id.wrapping_add(1).max(1);
        state.elements.insert(id, MediaElement::new(kind));
        id
    }

    pub fn element(&self, id: u32) -> Option<MediaElement> {
        self.lock().elements.get(&id).cloned()
    }

    fn with_element<F, R>(&self, id: u32, f: F) -> Result<R, MediaError>
    where
        F: FnOnce(&mut MediaElement) -> R,
    {
        let mut state = self.lock();
        let element = state
            .elements
            .get_mut(&id)
            .ok_or(MediaError::NotLoaded)?;
        Ok(f(element))
    }

    pub fn load(&self, id: u32, src: &str, duration_ms: u64) -> Result<Vec<MediaEvent>, MediaError> {
        self.with_element(id, |element| element.load(src, duration_ms))
    }

    pub fn play(&self, id: u32) -> Result<Vec<MediaEvent>, MediaError> {
        let mut state = self.lock();
        let element = state
            .elements
            .get_mut(&id)
            .ok_or(MediaError::NotLoaded)?;
        element.play()
    }

    pub fn pause(&self, id: u32) -> Result<Vec<MediaEvent>, MediaError> {
        self.with_element(id, |element| element.pause())
    }

    pub fn abort(&self, id: u32) -> Result<Vec<MediaEvent>, MediaError> {
        self.with_element(id, |element| element.abort())
    }

    pub fn suspend(&self, id: u32) -> Result<Vec<MediaEvent>, MediaError> {
        self.with_element(id, |element| element.suspend())
    }

    /// The ids of elements currently playing (used by the Android host's
    /// background lifecycle).
    pub fn playing_ids(&self) -> Vec<u32> {
        let state = self.lock();
        state
            .elements
            .iter()
            .filter(|(_, element)| {
                !element.paused && element.state == MediaState::Ready && !element.ended
            })
            .map(|(id, _)| *id)
            .collect()
    }

    /// Pause every playing element; returns the ids paused. The Android host
    /// calls this on pause when background audio is off (A8).
    pub fn pause_all_playing(&self) -> Vec<u32> {
        let mut state = self.lock();
        let mut paused = Vec::new();
        for (id, element) in state.elements.iter_mut() {
            if !element.paused && element.state == MediaState::Ready && !element.ended {
                element.pause();
                paused.push(*id);
            }
        }
        paused
    }

    pub fn seek(&self, id: u32, time_ms: u64) -> Result<Vec<MediaEvent>, MediaError> {
        self.with_element(id, |element| element.seek(time_ms))
    }

    pub fn advance(&self, id: u32, delta_ms: u64) -> Result<Vec<MediaEvent>, MediaError> {
        self.with_element(id, |element| element.advance(delta_ms))
    }

    pub fn remove(&self, id: u32) -> bool {
        self.lock().elements.remove(&id).is_some()
    }

    /// Add a `<track>`-style text track to an element's text tracks.
    pub fn add_text_track(
        &self,
        id: u32,
        kind: &str,
        label: &str,
        language: &str,
    ) -> Result<u32, MediaError> {
        let kind = TextTrackKind::parse(kind).ok_or_else(|| {
            MediaError::Failed(format!("unknown text track kind {kind:?}"))
        })?;
        self.with_element(id, |element| element.add_text_track(kind, label, language))
    }

    pub fn add_cue(
        &self,
        id: u32,
        track_id: u32,
        start_ms: u64,
        end_ms: u64,
        text: &str,
    ) -> Result<u32, MediaError> {
        self.with_element(id, |element| {
            element.add_cue(track_id, start_ms, end_ms, text)
        })?
    }

    pub fn set_text_track_mode(
        &self,
        id: u32,
        track_id: u32,
        mode: &str,
    ) -> Result<bool, MediaError> {
        let mode = TextTrackMode::parse(mode).ok_or_else(|| {
            MediaError::Failed(format!("unknown text track mode {mode:?}"))
        })?;
        self.with_element(id, |element| element.set_text_track_mode(track_id, mode))
    }

    pub fn active_cues(
        &self,
        id: u32,
        track_id: Option<u32>,
        time_ms: u64,
    ) -> Result<Vec<TextTrackCue>, MediaError> {
        self.with_element(id, |element| element.active_cues(track_id, time_ms))
    }

    /// Render the active cues at `time_ms` as overlay text lines.
    pub fn active_cue_lines(
        &self,
        id: u32,
        track_id: Option<u32>,
        time_ms: u64,
    ) -> Result<Vec<String>, MediaError> {
        Ok(self
            .active_cues(id, track_id, time_ms)?
            .into_iter()
            .map(|cue| cue.text)
            .collect())
    }

    pub fn text_tracks(&self, id: u32) -> Result<Vec<TextTrack>, MediaError> {
        self.with_element(id, |element| element.text_tracks.clone())
    }

    pub fn probe(&self, id: u32) -> Result<MediaProbe, MediaError> {
        self.with_element(id, |element| element.probe())?
    }

    pub fn probe_with(
        &self,
        id: u32,
        decoder: &dyn MediaDecoder,
    ) -> Result<MediaProbe, MediaError> {
        self.with_element(id, |element| element.probe_with(decoder))?
    }

    pub fn video_frame(
        &self,
        id: u32,
        width: u32,
        height: u32,
        time_ms: u64,
    ) -> Result<MediaFrame, MediaError> {
        self.with_element(id, |element| element.video_frame(width, height, time_ms))?
    }

    pub fn video_frame_with(
        &self,
        id: u32,
        decoder: &dyn MediaDecoder,
        width: u32,
        height: u32,
        time_ms: u64,
    ) -> Result<MediaFrame, MediaError> {
        self.with_element(id, |element| {
            element.video_frame_with(decoder, width, height, time_ms)
        })?
    }

    pub fn video_frame_now(
        &self,
        id: u32,
        width: u32,
        height: u32,
    ) -> Result<MediaFrame, MediaError> {
        self.with_element(id, |element| element.video_frame_now(width, height))?
    }

    /// Hand one element's current frame to the host media device sink.
    pub fn present_to_sink(
        &self,
        id: u32,
        sink: &mut dyn MediaSink,
    ) -> Result<SinkFrame, MediaError> {
        let frame = {
            let mut state = self.lock();
            let element = state
                .elements
                .get(&id)
                .ok_or(MediaError::NotLoaded)?;
            let frame = element.sink_frame(id);
            state.presented += 1;
            state.last_frame = Some(frame.clone());
            frame
        };
        sink.present(&frame);
        Ok(frame)
    }

    /// Present every playing element to `sink` (the host pump's media tile).
    pub fn present_playing(&self, sink: &mut dyn MediaSink) -> Vec<SinkFrame> {
        let ids: Vec<u32> = {
            let state = self.lock();
            state
                .elements
                .iter()
                .filter(|(_, element)| {
                    !element.paused
                        && element.state == MediaState::Ready
                        && !element.ended
                })
                .map(|(id, _)| *id)
                .collect()
        };
        let mut frames = Vec::new();
        for id in ids {
            if let Ok(frame) = self.present_to_sink(id, sink) {
                frames.push(frame);
            }
        }
        frames
    }

    /// Present one element to a throwaway sink and keep the last frame.
    pub fn present(&self, id: u32) -> Result<SinkFrame, MediaError> {
        let mut sink = RecordingSink::new();
        self.present_to_sink(id, &mut sink)
    }

    pub fn presented_count(&self) -> usize {
        self.lock().presented
    }

    pub fn last_presented(&self) -> Option<SinkFrame> {
        self.lock().last_frame.clone()
    }

    /// Register the `__jawn_media_*` host functions and evaluate
    /// `JAWNOS_MEDIA_SHIM_JS`.
    pub fn install_host_functions(&self, runtime: &mut dyn JsRuntime) -> Result<(), JsError> {
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_create",
            crate::hardening::guard_host(Box::new(move |args| {
                let kind = args
                    .first()
                    .and_then(JsValue::as_str)
                    .unwrap_or("audio")
                    .to_ascii_lowercase();
                let media_kind = if kind == "video" {
                    MediaKind::Video
                } else {
                    MediaKind::Audio
                };
                Ok(JsValue::Number(hub.create(media_kind) as f64))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_load",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let src = string_arg(args.get(1), "media source")?;
                let duration = args
                    .get(2)
                    .and_then(JsValue::as_f64)
                    .filter(|value| *value >= 0.0)
                    .map(|value| value as u64)
                    .unwrap_or(0);
                let events = hub
                    .load(id, &src, duration)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(events_string(&events)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_play",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let events = hub
                    .play(id)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(events_string(&events)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_pause",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let events = hub
                    .pause(id)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(events_string(&events)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_abort",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let events = hub
                    .abort(id)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(events_string(&events)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_suspend",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let events = hub
                    .suspend(id)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(events_string(&events)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_seek",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let time = number_arg(args.get(1), "media seek time")?;
                let events = hub
                    .seek(id, time.max(0.0) as u64)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(events_string(&events)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_advance",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let delta = number_arg(args.get(1), "media advance delta")?;
                let events = hub
                    .advance(id, delta.max(0.0) as u64)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(events_string(&events)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_set_volume",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let percent = number_arg(args.get(1), "media volume")? as i32;
                let events = hub
                    .with_element(id, |element| element.set_volume_percent(percent))
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(events_string(&events)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_set_muted",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let muted = args.get(1).and_then(JsValue::as_bool).unwrap_or(false);
                let events = hub
                    .with_element(id, |element| element.set_muted(muted))
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(events_string(&events)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_set_rate",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let rate = number_arg(args.get(1), "media playback rate")? as i32;
                let events = hub
                    .with_element(id, |element| element.set_playback_rate(rate))
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(events_string(&events)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_set_loop",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let looping = args.get(1).and_then(JsValue::as_bool).unwrap_or(false);
                let events = hub
                    .with_element(id, |element| element.set_loop(looping))
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(events_string(&events)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_set_default_rate",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let rate = number_arg(args.get(1), "media default playback rate")? as i32;
                let events = hub
                    .with_element(id, |element| element.set_default_playback_rate(rate))
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(events_string(&events)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_state",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let element = hub
                    .element(id)
                    .ok_or_else(|| JsError::new("unknown media element"))?;
                Ok(JsValue::String(format!(
                    "{{\"currentTime\":{},\"duration\":{},\"paused\":{},\"ended\":{},\
                     \"volume\":{},\"muted\":{},\"playbackRate\":{},\"defaultPlaybackRate\":{},\\n                     \"codec\":{},\"state\":{},\"error\":{}}}",
                    element.current_time_ms,
                    element.duration_ms,
                    element.paused,
                    element.ended,
                    element.volume_percent,
                    element.muted,
                    element.playback_rate,
                    element.default_playback_rate,
                    json_quote(&element.codec()),
                    state_quote(element.state),
                    match &element.error {
                        Some(error) => format!("\"{}\"", error.replace('"', "\\\"")),
                        None => "null".to_string(),
                    }
                )))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_present",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let frame = hub
                    .present(id)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(frame_json(&frame)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_remove",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(JsValue::Bool(hub.remove(id)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_add_track",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let kind = string_arg(args.get(1), "text track kind")?;
                let label = string_arg(args.get(2), "text track label")?;
                let language = string_arg(args.get(3), "text track language")?;
                let track = hub
                    .add_text_track(id, &kind, &label, &language)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Number(track as f64))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_add_cue",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let track = id_arg(args.get(1))?;
                let start = number_arg(args.get(2), "cue start")?.max(0.0) as u64;
                let end = number_arg(args.get(3), "cue end")?.max(0.0) as u64;
                let text = string_arg(args.get(4), "cue text")?;
                let cue = hub
                    .add_cue(id, track, start, end, &text)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Number(cue as f64))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_track_mode",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let track = id_arg(args.get(1))?;
                let mode = string_arg(args.get(2), "text track mode")?;
                let changed = hub
                    .set_text_track_mode(id, track, &mode)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(changed))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_active_cues",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let track = id_arg(args.get(1))?;
                let time = number_arg(args.get(2), "cue time")?.max(0.0) as u64;
                let track_id = if track == 0 { None } else { Some(track) };
                let cues = hub
                    .active_cues(id, track_id, time)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(cues_json(&cues)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_active_cue_lines",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let track = id_arg(args.get(1))?;
                let time = number_arg(args.get(2), "cue time")?.max(0.0) as u64;
                let track_id = if track == 0 { None } else { Some(track) };
                let lines = hub
                    .active_cue_lines(id, track_id, time)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(lines_json(&lines)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_tracks",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let tracks = hub
                    .text_tracks(id)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(tracks_json(&tracks)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_probe",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let probe = hub
                    .probe(id)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(probe_json(&probe)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_video_frame",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let width = u32_arg(args.get(1), "video frame width")?;
                let height = u32_arg(args.get(2), "video frame height")?;
                let time_ms = args
                    .get(3)
                    .and_then(JsValue::as_f64)
                    .filter(|value| *value >= 0.0)
                    .unwrap_or(0.0) as u64;
                let frame = hub
                    .video_frame(id, width, height, time_ms)
                    .map_err(|error| JsError::new(error.to_string()))?;
                let data = crate::pins::base64_encode(&frame.pixels);
                Ok(JsValue::String(format!(
                    "{{\"id\":{},\"width\":{},\"height\":{},\"time\":{},\"data\":\"{}\"}}",
                    id, frame.width, frame.height, frame.time_ms, data
                )))
            })),
        )?;
        let sources = MediaSourceHub::new();
        let sources_handle = sources.clone();
        runtime.define_host_function(
            "__jawn_media_source_create",
            crate::hardening::guard_host(Box::new(move |_args| Ok(JsValue::Number(sources_handle.create() as f64)))),
        )?;
        let sources_handle = sources.clone();
        runtime.define_host_function(
            "__jawn_media_source_duration",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(match sources_handle.duration(id) {
                    Some(seconds) => JsValue::Number(seconds),
                    None => JsValue::Null,
                })
            })),
        )?;
        let sources_handle = sources.clone();
        runtime.define_host_function(
            "__jawn_media_source_set_duration",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let seconds = number_arg(args.get(1), "media source duration")?;
                Ok(JsValue::Bool(sources_handle.set_duration(id, seconds)))
            })),
        )?;
        let sources_handle = sources.clone();
        runtime.define_host_function(
            "__jawn_media_source_ready_state",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(match sources_handle.ready_state(id) {
                    Some(state) => JsValue::String(state),
                    None => JsValue::Null,
                })
            })),
        )?;
        let sources_handle = sources.clone();
        runtime.define_host_function(
            "__jawn_media_source_add_buffer",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let mime = string_arg(args.get(1), "source buffer MIME type")?;
                let buffer = sources_handle
                    .add_source_buffer(id, &mime)
                    .map_err(|error| JsError::new(error))?;
                Ok(JsValue::Number(buffer as f64))
            })),
        )?;
        let sources_handle = sources.clone();
        runtime.define_host_function(
            "__jawn_media_source_remove_buffer",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let buffer = id_arg(args.get(1))?;
                Ok(JsValue::Bool(sources_handle.remove_source_buffer(id, buffer)))
            })),
        )?;
        let sources_handle = sources.clone();
        runtime.define_host_function(
            "__jawn_media_source_end_of_stream",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let error = args
                    .get(1)
                    .and_then(JsValue::as_str)
                    .unwrap_or("");
                let error = if error.is_empty() { None } else { Some(error) };
                Ok(JsValue::Bool(sources_handle.end_of_stream(id, error)))
            })),
        )?;
        let sources_handle = sources.clone();
        runtime.define_host_function(
            "__jawn_media_source_append",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let buffer = id_arg(args.get(1))?;
                let byte_count = number_arg(args.get(2), "source buffer append size")?;
                if byte_count < 0.0 || byte_count.fract() != 0.0 {
                    return Err(JsError::new(
                        "source buffer append size must be a non-negative integer",
                    ));
                }
                sources_handle
                    .append_buffer(id, buffer, byte_count as usize)
                    .map_err(|error| JsError::new(error))?;
                Ok(JsValue::Bool(true))
            })),
        )?;
        let sources_handle = sources.clone();
        runtime.define_host_function(
            "__jawn_media_source_remove_range",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let buffer = id_arg(args.get(1))?;
                let start = number_arg(args.get(2), "source buffer range start")?;
                let end = number_arg(args.get(3), "source buffer range end")?;
                sources_handle
                    .remove_buffer_range(id, buffer, start, end)
                    .map_err(|error| JsError::new(error))?;
                Ok(JsValue::Bool(true))
            })),
        )?;
        let sources_handle = sources.clone();
        runtime.define_host_function(
            "__jawn_media_source_abort",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let buffer = id_arg(args.get(1))?;
                Ok(JsValue::Bool(sources_handle.abort_buffer(id, buffer)))
            })),
        )?;
        let sources_handle = sources.clone();
        runtime.define_host_function(
            "__jawn_media_source_buffer_mode",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let buffer = id_arg(args.get(1))?;
                let mode = string_arg(args.get(2), "source buffer mode")?;
                Ok(JsValue::Bool(
                    sources_handle.set_source_buffer_mode(id, buffer, &mode),
                ))
            })),
        )?;
        let sources_handle = sources.clone();
        runtime.define_host_function(
            "__jawn_media_source_buffered",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let buffer = id_arg(args.get(1))?;
                Ok(match sources_handle.buffered(id, buffer) {
                    Some(text) => JsValue::String(text),
                    None => JsValue::Null,
                })
            })),
        )?;
        let sources_handle = sources.clone();
        runtime.define_host_function(
            "__jawn_media_source_buffer_info",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let buffer = id_arg(args.get(1))?;
                Ok(match sources_handle.source_buffer_json(id, buffer) {
                    Some(text) => JsValue::String(text),
                    None => JsValue::Null,
                })
            })),
        )?;
        let sources_handle = sources.clone();
        runtime.define_host_function(
            "__jawn_media_source_remove",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(JsValue::Bool(sources_handle.remove(id)))
            })),
        )?;
        runtime.eval(JAWNOS_MEDIA_SHIM_JS)?;
        Ok(())
    }
}

/// JavaScript that exposes the host functions as a synchronous helper plus
/// the `jawnosVideo`/`jawnosAudio` element shims.
pub const JAWNOS_MEDIA_SHIM_JS: &str = r#"
(function () {
  function fire(target, csv) {
    if (!csv) { return; }
    var names = String(csv).split(",");
    for (var i = 0; i < names.length; i++) {
      if (!names[i]) { continue; }
      var event = { type: names[i], target: target, currentTarget: target };
      var handler = target["on" + names[i]];
      if (typeof handler === "function") { handler.call(target, event); }
      var list = target._listeners[names[i]] || [];
      for (var j = 0; j < list.length; j++) { list[j].call(target, event); }
    }
  }
  globalThis.jawnosMedia = {
    create: function (kind) {
      var label = String(kind === undefined ? "audio" : kind).toLowerCase() === "video"
        ? "video" : "audio";
      var id = __jawn_media_create(label);
      var element = {
        _id: id,
        _kind: label,
        tagName: label.toUpperCase(),
        nodeName: label.toUpperCase(),
        _listeners: {},
        onloadstart: null,
        onloadedmetadata: null,
        oncanplay: null,
        onplay: null,
        onplaying: null,
        onpause: null,
        onseeking: null,
        onseeked: null,
        ontimeupdate: null,
        onended: null,
        onvolumechange: null,
        onratechange: null,
        onerror: null,
        onloadeddata: null,
        ondurationchange: null,
        oncanplaythrough: null,
        onwaiting: null,
        onstalled: null,
        onsuspend: null,
        onabort: null,
        onemptied: null,
        onprogress: null,
        load: function (src, durationMs) {
          fire(this, __jawn_media_load(this._id, String(src), Number(durationMs) || 0));
        },
        play: function () { fire(this, __jawn_media_play(this._id)); },
        pause: function () { fire(this, __jawn_media_pause(this._id)); },
        seek: function (ms) { fire(this, __jawn_media_seek(this._id, Number(ms) || 0)); },
        advance: function (ms) { fire(this, __jawn_media_advance(this._id, Number(ms) || 0)); },
        abort: function () { fire(this, __jawn_media_abort(this._id)); },
        suspend: function () { fire(this, __jawn_media_suspend(this._id)); },
        activeCues: function (seconds, trackId) {
          return JSON.parse(String(__jawn_media_active_cue_lines(
            this._id, Number(trackId) || 0, Math.round((Number(seconds) || 0) * 1000)
          )));
        },
        addEventListener: function (type, fn) {
          if (!this._listeners[type]) { this._listeners[type] = []; }
          this._listeners[type].push(fn);
        },
        removeEventListener: function (type, fn) {
          var list = this._listeners[type];
          if (!list) { return; }
          var index = list.indexOf(fn);
          if (index >= 0) { list.splice(index, 1); }
        },
        property: function () { return JSON.parse(String(__jawn_media_state(this._id))); },
        present: function () { return JSON.parse(String(__jawn_media_present(this._id))); },
        canPlayType: function (type) {
          var text = String(type === undefined ? "" : type).toLowerCase();
          if (text === "") { return "maybe"; }
          return text.indexOf(label + "/") === 0 ? "maybe" : "";
        }
      };
      Object.defineProperty(element, "currentTime", {
        get: function () { return this.property().currentTime / 1000; },
        set: function (value) { this.seek(Number(value) * 1000); }
      });
      Object.defineProperty(element, "duration", {
        get: function () { return this.property().duration / 1000; }
      });
      Object.defineProperty(element, "paused", {
        get: function () { return !!this.property().paused; }
      });
      Object.defineProperty(element, "ended", {
        get: function () { return !!this.property().ended; }
      });
      Object.defineProperty(element, "volume", {
        get: function () { return this.property().volume / 100; },
        set: function (value) {
          fire(this, __jawn_media_set_volume(this._id, Math.round(Number(value) * 100)));
        }
      });
      Object.defineProperty(element, "muted", {
        get: function () { return !!this.property().muted; },
        set: function (value) { fire(this, __jawn_media_set_muted(this._id, !!value)); }
      });
      Object.defineProperty(element, "playbackRate", {
        get: function () { return this.property().playbackRate / 100; },
        set: function (value) {
          fire(this, __jawn_media_set_rate(this._id, Math.round(Number(value) * 100)));
        }
      });
      Object.defineProperty(element, "loop", {
        get: function () { return !!this._loop; },
        set: function (value) {
          this._loop = !!value;
          fire(this, __jawn_media_set_loop(this._id, !!value));
        }
      });
      Object.defineProperty(element, "defaultPlaybackRate", {
        get: function () { return this.property().defaultPlaybackRate / 100; },
        set: function (value) {
          var rate = Number(value);
          fire(this, __jawn_media_set_default_rate(this._id, Math.round(rate * 100)));
        }
      });
      element.textTracks = [];
      element.addTextTrack = function (kind, label, language) {
        var element = this;
        var kindName = String(kind === undefined ? "subtitles" : kind);
        var trackId = Number(__jawn_media_add_track(
          element._id, kindName, String(label === undefined ? "" : label),
          String(language === undefined ? "" : language)
        ));
        var track = {
          _id: trackId,
          kind: kindName,
          label: String(label === undefined ? "" : label),
          language: String(language === undefined ? "" : language),
          cues: [],
          _listeners: {},
          oncuechange: null,
          addCue: function (startTime, endTime, text) {
            var startMs = Math.round(Number(startTime) * 1000);
            var endMs = Math.round(Number(endTime) * 1000);
            var textValue = String(text === undefined ? "" : text);
            var cueId = Number(__jawn_media_add_cue(
              element._id, trackId, startMs, endMs, textValue
            ));
            var cue = {
              id: cueId,
              startTime: Number(startTime),
              endTime: Number(endTime),
              text: textValue
            };
            this.cues.push(cue);
            var event = { type: "cuechange", target: track, currentTarget: track,
              track: track };
            if (typeof track.oncuechange === "function") {
              track.oncuechange.call(track, event);
            }
            var list = track._listeners.cuechange || [];
            for (var i = 0; i < list.length; i++) { list[i].call(track, event); }
            return cue;
          },
          activeCuesAt: function (timeMs) {
            return JSON.parse(String(__jawn_media_active_cues(
              element._id, trackId, Number(timeMs) || 0
            )));
          },
          setMode: function (mode) {
            var name = String(mode);
            if (__jawn_media_track_mode(element._id, trackId, name)) {
              this._mode = name;
              var event = { type: "change", target: this, currentTarget: this };
              var list = this._listeners.change || [];
              if (typeof this.onchange === "function") { this.onchange.call(this, event); }
              for (var i = 0; i < list.length; i++) { list[i].call(this, event); }
            }
          },
          addEventListener: function (type, fn) {
            if (!this._listeners[type]) { this._listeners[type] = []; }
            this._listeners[type].push(fn);
          }
        };
        Object.defineProperty(track, "mode", {
          get: function () { return this._mode === undefined ? "showing" : this._mode; },
          set: function (value) { this.setMode(String(value)); }
        });
        element.textTracks.push(track);
        return track;
      };
      element.activeTextCues = function (timeMs) {
        return JSON.parse(String(__jawn_media_active_cues(
          this._id, 0, Number(timeMs) || 0
        )));
      };
      element.probe = function () {
        return JSON.parse(String(__jawn_media_probe(this._id)));
      };
      element.getVideoFrame = function (width, height, timeMs) {
        var time = timeMs === undefined || timeMs === null
          ? Math.round(this.property().currentTime)
          : Math.round(Number(timeMs) || 0);
        return JSON.parse(String(__jawn_media_video_frame(
          this._id, Number(width) || 1, Number(height) || 1, time
        )));
      };
      if (label === "video") {
        Object.defineProperty(element, "videoWidth", {
          get: function () {
            var info = this.probe();
            for (var i = 0; i < info.tracks.length; i++) {
              if (info.tracks[i].kind === "video") { return Number(info.tracks[i].width) || 0; }
            }
            return 0;
          }
        });
        Object.defineProperty(element, "videoHeight", {
          get: function () {
            var info = this.probe();
            for (var i = 0; i < info.tracks.length; i++) {
              if (info.tracks[i].kind === "video") { return Number(info.tracks[i].height) || 0; }
            }
            return 0;
          }
        });
      }
      return element;
    }
  };
  globalThis.jawnosVideo = {
    create: function () { return globalThis.jawnosMedia.create("video"); }
  };
  globalThis.jawnosAudio = {
    create: function () { return globalThis.jawnosMedia.create("audio"); }
  };
  function sourceBuffered(text) {
    var ranges = (text === null || text === undefined)
      ? []
      : JSON.parse(String(text));
    return {
      length: ranges.length,
      start: function (index) { return ranges[index][0]; },
      end: function (index) { return ranges[index][1]; }
    };
  }
  globalThis.jawnosMediaSource = {
    create: function () {
      var id = Number(__jawn_media_source_create());
      var source = {
        _id: id,
        _buffers: [],
        addSourceBuffer: function (mime) {
          var mimeText = String(mime);
          var bufferId = Number(__jawn_media_source_add_buffer(source._id, mimeText));
          var buffer = {
            id: bufferId,
            mimeType: mimeText,
            appendBuffer: function (data) {
              var length = 0;
              if (data && typeof data.byteLength === "number") { length = data.byteLength; }
              else if (data && typeof data.length === "number") { length = data.length; }
              return __jawn_media_source_append(source._id, bufferId, Number(length) || 0);
            },
            remove: function (start, end) {
              return __jawn_media_source_remove_range(
                source._id, bufferId, Number(start) || 0, Number(end) || 0
              );
            },
            abort: function () {
              return __jawn_media_source_abort(source._id, bufferId);
            }
          };
          Object.defineProperty(buffer, "buffered", {
            get: function () {
              return sourceBuffered(__jawn_media_source_buffered(source._id, bufferId));
            }
          });
          Object.defineProperty(buffer, "updating", {
            get: function () {
              var info = __jawn_media_source_buffer_info(source._id, bufferId);
              return info === null ? false : !!JSON.parse(String(info)).updating;
            }
          });
          Object.defineProperty(buffer, "mode", {
            get: function () {
              var info = __jawn_media_source_buffer_info(source._id, bufferId);
              return info === null ? "segments" : String(JSON.parse(String(info)).mode);
            },
            set: function (value) {
              __jawn_media_source_buffer_mode(source._id, bufferId, String(value));
            }
          });
          source._buffers.push(buffer);
          return buffer;
        },
        removeSourceBuffer: function (buffer) {
          var bufferId = buffer && buffer.id !== undefined ? buffer.id : Number(buffer);
          var removed = !!__jawn_media_source_remove_buffer(source._id, bufferId);
          if (removed) {
            for (var i = source._buffers.length - 1; i >= 0; i -= 1) {
              if (source._buffers[i].id === bufferId) { source._buffers.splice(i, 1); }
            }
          }
          return removed;
        },
        endOfStream: function (error) {
          var name = error === undefined || error === null ? "" : String(error);
          return !!__jawn_media_source_end_of_stream(source._id, name);
        },
        remove: function () { return __jawn_media_source_remove(source._id); }
      };
      Object.defineProperty(source, "sourceBuffers", {
        get: function () { return source._buffers.slice(); }
      });
      Object.defineProperty(source, "readyState", {
        get: function () {
          var state = __jawn_media_source_ready_state(source._id);
          return state === null ? "closed" : String(state);
        }
      });
      Object.defineProperty(source, "duration", {
        get: function () {
          var value = __jawn_media_source_duration(source._id);
          return value === null || value === undefined ? NaN : Number(value);
        },
        set: function (value) {
          __jawn_media_source_set_duration(source._id, Number(value));
        }
      });
      return source;
    }
  };
  if (!globalThis.MediaSource) {
    globalThis.MediaSource = globalThis.jawnosMediaSource;
  }
})();
"#;

fn state_quote(state: MediaState) -> &'static str {
    match state {
        MediaState::Empty => "\"empty\"",
        MediaState::Loading => "\"loading\"",
        MediaState::Ready => "\"ready\"",
        MediaState::Error => "\"error\"",
    }
}

fn events_string(events: &[MediaEvent]) -> String {
    events
        .iter()
        .map(|event| event.as_str())
        .collect::<Vec<_>>()
        .join(",")
}

fn json_quote(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
    out.push('"');
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn cues_json(cues: &[TextTrackCue]) -> String {
    let mut out = String::from("[");
    for (index, cue) in cues.iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        out.push_str(&format!(
            "{{\"id\":{},\"startTime\":{:.3},\"endTime\":{:.3},\"text\":{}}}",
            cue.id,
            cue.start_ms as f64 / 1000.0,
            cue.end_ms as f64 / 1000.0,
            json_quote(&cue.text)
        ));
    }
    out.push(']');
    out
}

fn lines_json(lines: &[String]) -> String {
    let mut out = String::from("[");
    for (index, line) in lines.iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        out.push_str(&json_quote(line));
    }
    out.push(']');
    out
}

fn tracks_json(tracks: &[TextTrack]) -> String {
    let mut out = String::from("[");
    for (index, track) in tracks.iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        out.push_str(&format!(
            "{{\"id\":{},\"kind\":\"{}\",\"label\":{},\"language\":{},\"mode\":\"{}\",\"cues\":{}}}",
            track.id,
            track.kind.as_str(),
            json_quote(&track.label),
            json_quote(&track.language),
            track.mode.as_str(),
            track.cues.len()
        ));
    }
    out.push(']');
    out
}

fn probe_json(probe: &MediaProbe) -> String {
    let mut tracks = String::from("[");
    for (index, track) in probe.tracks.iter().enumerate() {
        if index > 0 {
            tracks.push(',');
        }
        tracks.push_str(&format!(
            "{{\"id\":{},\"kind\":\"{}\",\"codec\":{},\"width\":{},\"height\":{},\
             \"sampleRate\":{},\"channels\":{}}}",
            track.id,
            track.kind.as_str(),
            json_quote(&track.codec),
            track.width.map(|v| v.to_string()).unwrap_or_else(|| "null".to_string()),
            track.height.map(|v| v.to_string()).unwrap_or_else(|| "null".to_string()),
            track.sample_rate.map(|v| v.to_string()).unwrap_or_else(|| "null".to_string()),
            track.channels.map(|v| v.to_string()).unwrap_or_else(|| "null".to_string())
        ));
    }
    tracks.push(']');
    format!(
        "{{\"container\":{},\"duration\":{},\"tracks\":{}}}",
        json_quote(&probe.container),
        probe.duration_ms,
        tracks
    )
}

fn frame_json(frame: &SinkFrame) -> String {
    let kind = match frame.kind {
        MediaKind::Audio => "\"audio\"",
        MediaKind::Video => "\"video\"",
    };
    format!(
        "{{\"elementId\":{},\"kind\":{},\"src\":{},\"state\":{},\"currentTime\":{},\
         \"duration\":{},\"volume\":{},\"muted\":{},\"paused\":{},\"ended\":{},\n         \"playbackRate\":{},\"defaultPlaybackRate\":{},\"codec\":{}}}",
        frame.element_id,
        kind,
        json_quote(&frame.src),
        state_quote(frame.state),
        frame.time_ms,
        frame.duration_ms,
        frame.volume_percent,
        frame.muted,
        frame.paused,
        frame.ended,
        frame.playback_rate,
        frame.default_playback_rate,
        json_quote(&frame.codec)
    )
}

fn id_arg(value: Option<&JsValue>) -> Result<u32, JsError> {
    let number = value
        .and_then(JsValue::as_f64)
        .filter(|number| *number >= 0.0 && *number <= u32::MAX as f64)
        .ok_or_else(|| JsError::new("media id must be a non-negative number"))?;
    Ok(number as u32)
}

fn u32_arg(value: Option<&JsValue>, what: &str) -> Result<u32, JsError> {
    let number = value
        .and_then(JsValue::as_f64)
        .filter(|number| *number >= 0.0 && *number <= u32::MAX as f64)
        .ok_or_else(|| JsError::new(format!("{what} must be a non-negative number")))?;
    Ok(number as u32)
}

fn number_arg(value: Option<&JsValue>, what: &str) -> Result<f64, JsError> {
    value
        .and_then(JsValue::as_f64)
        .filter(|number| number.is_finite())
        .ok_or_else(|| JsError::new(format!("{what} must be a number")))
}

fn string_arg(value: Option<&JsValue>, what: &str) -> Result<String, JsError> {
    value
        .and_then(JsValue::as_str)
        .map(|text| text.to_string())
        .ok_or_else(|| JsError::new(format!("{what} must be a string")))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::test_support::RecordingRuntime;
    use crate::Page;

    #[test]
    fn media_element_load_play_advance_and_end() {
        let mut element = MediaElement::new(MediaKind::Audio);
        assert_eq!(element.state, MediaState::Empty);
        assert!(matches!(element.play(), Err(MediaError::NotLoaded)));

        let events = element.load("/song.mp3", 1000);
        assert_eq!(
            events,
            vec![
                MediaEvent::LoadStart,
                MediaEvent::LoadedMetadata,
                MediaEvent::LoadedData,
                MediaEvent::DurationChange,
                MediaEvent::CanPlay,
                MediaEvent::CanPlayThrough
            ]
        );
        assert_eq!(element.state, MediaState::Ready);
        assert!(element.paused);
        assert_eq!(element.duration_ms, 1000);

        let events = element.play().unwrap();
        assert_eq!(events, vec![MediaEvent::Play, MediaEvent::Playing]);
        assert!(!element.paused);
        assert_eq!(element.advance(400), vec![MediaEvent::TimeUpdate]);
        assert_eq!(element.current_time_ms, 400);

        assert_eq!(element.set_playback_rate(200), vec![MediaEvent::RateChange]);
        assert_eq!(element.advance(200), vec![MediaEvent::TimeUpdate]);
        assert_eq!(element.current_time_ms, 800);
        let events = element.advance(200);
        assert_eq!(events, vec![MediaEvent::TimeUpdate, MediaEvent::Ended]);
        assert!(element.ended);
        assert!(element.paused);
        assert_eq!(element.current_time_ms, 1000);
        assert!(element.advance(100).is_empty());

        let events = element.play().unwrap();
        assert_eq!(events, vec![MediaEvent::Play, MediaEvent::Playing]);
        assert_eq!(element.current_time_ms, 0);
        assert!(!element.ended);
    }

    #[test]
    fn media_element_pause_seek_volume_and_errors() {
        let mut element = MediaElement::new(MediaKind::Video);
        element.load("/clip.mp4", 500);
        element.play().unwrap();
        assert_eq!(element.pause(), vec![MediaEvent::Pause]);
        assert!(element.pause().is_empty());
        assert_eq!(
            element.seek(900),
            vec![MediaEvent::Seeking, MediaEvent::TimeUpdate, MediaEvent::Seeked]
        );
        assert_eq!(element.current_time_ms, 500);
        element.seek(100);
        assert_eq!(element.current_time_ms, 100);

        assert!(element.set_volume_percent(150).is_empty());
        assert_eq!(element.volume_percent, 100);
        assert!(element.set_volume_percent(100).is_empty());
        assert_eq!(element.set_volume_percent(50), vec![MediaEvent::VolumeChange]);
        assert_eq!(element.set_volume_percent(150), vec![MediaEvent::VolumeChange]);
        assert_eq!(element.volume_percent, 100);
        assert_eq!(element.set_muted(true), vec![MediaEvent::VolumeChange]);
        assert!(element.set_muted(true).is_empty());
        assert_eq!(element.set_playback_rate(0), vec![MediaEvent::RateChange]);
        assert_eq!(element.playback_rate, 25);
        assert_eq!(element.set_playback_rate(250), vec![MediaEvent::RateChange]);

        let mut broken = MediaElement::new(MediaKind::Audio);
        assert_eq!(broken.load("", 1000), vec![MediaEvent::LoadStart, MediaEvent::Error]);
        assert_eq!(broken.state, MediaState::Error);
        assert!(matches!(broken.play(), Err(MediaError::Failed(_))));
    }

    #[test]
    fn media_loop_wraps_at_end_and_default_rate_is_stored() {
        // Non-looping playback still ends and pauses at the duration.
        let mut element = MediaElement::new(MediaKind::Audio);
        element.load("/clip.mp3", 1000);
        element.play().unwrap();
        element.advance(1000);
        assert!(element.ended);
        assert!(element.paused);
        assert_eq!(element.current_time_ms, 1000);

        // Looping wraps within the duration and keeps playing, no Ended event.
        let mut looping = MediaElement::new(MediaKind::Audio);
        looping.load("/loop.mp3", 1000);
        looping.set_loop(true);
        assert!(looping.is_looping());
        looping.play().unwrap();
        let events = looping.advance(1200);
        assert!(events.contains(&MediaEvent::TimeUpdate));
        assert!(!events.contains(&MediaEvent::Ended));
        assert!(!looping.ended);
        assert!(!looping.paused);
        assert_eq!(looping.current_time_ms, 200);
        looping.advance(900);
        assert!(!looping.ended);
        assert!(looping.current_time_ms < 1000);

        // Turning loop off restores end-at-duration behavior.
        looping.set_loop(false);
        assert!(!looping.is_looping());
        looping.current_time_ms = 950;
        let events = looping.advance(100);
        assert!(events.contains(&MediaEvent::Ended));
        assert!(looping.ended);

        // Default playback rate is stored and clamped like playback_rate.
        let mut rate = MediaElement::new(MediaKind::Video);
        rate.set_default_playback_rate(200);
        assert_eq!(rate.default_playback_rate(), 200);
        assert_eq!(rate.set_default_playback_rate(200), Vec::new());
        rate.set_default_playback_rate(0);
        assert_eq!(rate.default_playback_rate(), 25);
        rate.set_default_playback_rate(9999);
        assert_eq!(rate.default_playback_rate(), 400);
    }

    #[test]
    fn media_device_sink_records_presented_frames() {
        let hub = MediaHub::new();
        let id = hub.create(MediaKind::Video);
        hub.load(id, "/clip.mp4", 5000).unwrap();
        hub.play(id).unwrap();
        hub.advance(id, 1500).unwrap();
        let mut sink = RecordingSink::new();
        let frame = hub.present_to_sink(id, &mut sink).unwrap();
        assert_eq!(frame.element_id, id);
        assert_eq!(frame.kind, MediaKind::Video);
        assert_eq!(frame.src, "/clip.mp4");
        assert_eq!(frame.time_ms, 1500);
        assert_eq!(frame.duration_ms, 5000);
        assert!(!frame.paused);
        assert_eq!(sink.frames(), &[frame.clone()]);
        assert_eq!(hub.presented_count(), 1);
        assert_eq!(hub.last_presented(), Some(frame));

        let second = hub.create(MediaKind::Audio);
        hub.load(second, "/song.mp3", 1000).unwrap();
        hub.play(second).unwrap();
        let mut playing = RecordingSink::new();
        let frames = hub.present_playing(&mut playing);
        assert_eq!(frames.len(), 2, "both playing elements present");
        assert_eq!(playing.frames().len(), 2);
        assert!(hub.present_to_sink(999, &mut sink).is_err());
    }

    #[test]
    fn media_video_and_audio_shims_expose_the_sink_host() {
        let hub = MediaHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("jawnosVideo"))
            .expect("the video/audio shims are installed");
        assert!(shim.contains("jawnosAudio"));
        assert!(shim.contains("canPlayType"));
        assert!(shim.contains("__jawn_media_present"));
        let id = runtime
            .call_global("__jawn_media_create", &["video".into()])
            .unwrap()
            .as_f64()
            .unwrap();
        runtime
            .call_global(
                "__jawn_media_load",
                &[id.into(), "/clip.mp4".into(), 2000.0.into()],
            )
            .unwrap();
        runtime.call_global("__jawn_media_play", &[id.into()]).unwrap();
        let presented = runtime
            .call_global("__jawn_media_present", &[id.into()])
            .unwrap();
        let json = presented.as_str().unwrap();
        assert!(json.contains("\"kind\":\"video\""), "{json}");
        assert!(json.contains("\"src\":\"/clip.mp4\""), "{json}");
        assert!(json.contains("\"paused\":false"), "{json}");
        assert_eq!(hub.presented_count(), 1);
    }

    #[test]
    fn media_host_functions_cross_the_runtime_seam() {
        let hub = MediaHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("jawnosMedia")));
        let id = runtime
            .call_global("__jawn_media_create", &["audio".into()])
            .unwrap();
        let id = id.as_f64().unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_media_load",
                    &[id.into(), "/song.mp3".into(), 1000.0.into()]
                )
                .unwrap(),
            JsValue::String(
                "loadstart,loadedmetadata,loadeddata,durationchange,canplay,canplaythrough".into()
            )
        );
        assert_eq!(
            runtime
                .call_global("__jawn_media_play", &[id.into()])
                .unwrap(),
            JsValue::String("play,playing".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_media_advance", &[id.into(), 500.0.into()])
                .unwrap(),
            JsValue::String("timeupdate".into())
        );
        let state = runtime
            .call_global("__jawn_media_state", &[id.into()])
            .unwrap();
        let state = state.as_str().unwrap();
        assert!(state.contains("\"currentTime\":500"), "{state}");
        assert!(state.contains("\"paused\":false"), "{state}");
        assert_eq!(
            runtime
                .call_global("__jawn_media_set_muted", &[id.into(), true.into()])
                .unwrap(),
            JsValue::String("volumechange".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_media_remove", &[id.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert!(runtime
            .call_global("__jawn_media_play", &[id.into()])
            .is_err());
    }

    #[test]
    fn media_text_tracks_and_cues_activate_by_time() {
        let mut element = MediaElement::new(MediaKind::Video);
        element.load("/clip.mp4", 5000);
        let captions = element.add_text_track(TextTrackKind::Captions, "English", "en");
        let chapters = element.add_text_track(TextTrackKind::Chapters, "Chapters", "en");
        let hello = element.add_cue(captions, 0, 1000, "Hello").unwrap();
        element.add_cue(captions, 500, 1500, "World").unwrap();
        let chapter = element.add_cue(chapters, 0, 2000, "Opening").unwrap();
        assert!(element
            .add_cue(999, 0, 1000, "missing")
            .is_err());
        assert!(element.add_cue(captions, 2000, 1000, "backwards").is_err());
        assert!(element.add_cue(captions, 0, 1000, "  ").is_err());

        let at_start = element.active_cues(None, 0);
        assert_eq!(at_start.len(), 2, "captions plus chapters at t=0");
        assert!(at_start.iter().any(|cue| cue.text == "Hello"));
        assert!(at_start.iter().any(|cue| cue.text == "Opening"));

        let middle = element.active_cues(None, 600);
        assert!(middle.iter().any(|cue| cue.text == "Hello"));
        assert!(middle.iter().any(|cue| cue.text == "World"));

        let only_track = element.active_cues(Some(captions), 1200);
        assert_eq!(only_track.len(), 1);
        assert_eq!(only_track[0].text, "World");
        assert!(element.active_cues(None, 2500).is_empty());

        assert!(element.set_text_track_mode(captions, TextTrackMode::Disabled));
        assert!(element.active_cues(Some(captions), 600).is_empty());
        assert!(!element.set_text_track_mode(999, TextTrackMode::Hidden));
        assert!(element.set_text_track_mode(captions, TextTrackMode::Hidden));
        assert_eq!(element.active_cues(Some(captions), 600).len(), 2);

        assert!(element.remove_cue(captions, hello));
        assert!(!element.remove_cue(captions, hello));
        let remaining = element.active_cues(Some(captions), 600);
        assert_eq!(remaining.len(), 1);
        assert_eq!(remaining[0].text, "World");
        assert!(element.remove_cue(chapters, chapter));
        assert!(element.active_cues(None, 100).is_empty());
    }

    #[test]
    fn media_text_track_host_functions_cross_the_seam() {
        let hub = MediaHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("addTextTrack"))
            .expect("the text-track shim is installed");
        assert!(shim.contains("activeTextCues"));
        let id = runtime
            .call_global("__jawn_media_create", &["video".into()])
            .unwrap()
            .as_f64()
            .unwrap();
        runtime
            .call_global(
                "__jawn_media_load",
                &[id.into(), "/clip.mp4".into(), 5000.0.into()],
            )
            .unwrap();
        let track = runtime
            .call_global(
                "__jawn_media_add_track",
                &[
                    id.into(),
                    "captions".into(),
                    "English".into(),
                    "en".into(),
                ],
            )
            .unwrap()
            .as_f64()
            .unwrap();
        let cue = runtime
            .call_global(
                "__jawn_media_add_cue",
                &[
                    id.into(),
                    track.into(),
                    1000.0.into(),
                    2000.0.into(),
                    "Hello".into(),
                ],
            )
            .unwrap();
        assert!(cue.as_f64().unwrap() > 0.0);
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_media_active_cues",
                    &[id.into(), 0.0.into(), 1500.0.into()]
                )
                .unwrap(),
            JsValue::String(
                "[{\"id\":1,\"startTime\":1.000,\"endTime\":2.000,\"text\":\"Hello\"}]".into()
            )
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_media_active_cues",
                    &[id.into(), track.into(), 500.0.into()]
                )
                .unwrap(),
            JsValue::String("[]".into())
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_media_track_mode",
                    &[id.into(), track.into(), "disabled".into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_media_active_cues",
                    &[id.into(), 0.0.into(), 1500.0.into()]
                )
                .unwrap(),
            JsValue::String("[]".into())
        );
        let tracks = runtime
            .call_global("__jawn_media_tracks", &[id.into()])
            .unwrap();
        let tracks = tracks.as_str().unwrap();
        assert!(tracks.contains("\"kind\":\"captions\""), "{tracks}");
        assert!(tracks.contains("\"mode\":\"disabled\""), "{tracks}");
        assert!(runtime
            .call_global("__jawn_media_add_track", &[id.into(), "bogus".into(), "".into(), "".into()])
            .is_err());
    }

    #[test]
    fn media_probe_and_video_frame_seam() {
        let hub = MediaHub::new();
        let video = hub.create(MediaKind::Video);
        assert!(matches!(hub.probe(video), Err(MediaError::NotLoaded)));
        assert!(matches!(
            hub.video_frame_now(video, 2, 2),
            Err(MediaError::NotLoaded)
        ));
        hub.load(video, "/clip.mp4", 5000).unwrap();
        let probe = hub.probe(video).unwrap();
        assert_eq!(probe.container, "mp4");
        assert_eq!(probe.duration_ms, 5000);
        assert_eq!(probe.tracks.len(), 2);
        assert_eq!(probe.tracks[0].kind, DecodedTrackKind::Video);
        assert_eq!(probe.tracks[0].codec, "avc1");
        assert_eq!(probe.tracks[0].width, Some(640));
        assert_eq!(probe.tracks[0].height, Some(480));
        assert_eq!(probe.tracks[1].kind, DecodedTrackKind::Audio);
        assert_eq!(probe.tracks[1].sample_rate, Some(48_000));
        assert_eq!(probe.tracks[1].channels, Some(2));

        let frame = hub.video_frame(video, 2, 2, 0).unwrap();
        assert_eq!((frame.width, frame.height), (2, 2));
        assert_eq!(frame.time_ms, 0);
        assert_eq!(frame.pixels.len(), 16);
        assert_eq!(&frame.pixels[0..4], &[0, 0, 0, 255]);
        assert_eq!(&frame.pixels[4..8], &[127, 0, 1, 255]);
        assert_eq!(frame, hub.video_frame(video, 2, 2, 0).unwrap());
        let later = hub.video_frame(video, 2, 2, 100).unwrap();
        assert_ne!(frame.pixels, later.pixels);

        hub.play(video).unwrap();
        hub.advance(video, 1500).unwrap();
        let now = hub.video_frame_now(video, 2, 2).unwrap();
        assert_eq!(now.time_ms, 1500);

        assert!(matches!(
            hub.video_frame(video, 0, 2, 0),
            Err(MediaError::Failed(_))
        ));
        assert!(matches!(
            hub.video_frame(video, 2000, 2000, 0),
            Err(MediaError::Failed(_))
        ));

        let audio = hub.create(MediaKind::Audio);
        hub.load(audio, "/song.mp3", 1000).unwrap();
        let audio_probe = hub.probe(audio).unwrap();
        assert_eq!(audio_probe.container, "mp3");
        assert_eq!(audio_probe.tracks.len(), 1);
        assert_eq!(audio_probe.tracks[0].kind, DecodedTrackKind::Audio);
        assert!(matches!(
            hub.video_frame(audio, 2, 2, 0),
            Err(MediaError::Failed(_))
        ));

        let webm = hub.create(MediaKind::Video);
        hub.load(webm, "/cam.webm?token=1", 2000).unwrap();
        let probe = hub.probe(webm).unwrap();
        assert_eq!(probe.container, "webm");
        assert_eq!(probe.tracks[0].codec, "vp9");
        assert_eq!(probe.tracks[1].codec, "opus");
    }

    #[test]
    fn media_probe_and_frame_host_functions_cross_the_seam() {
        let hub = MediaHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("getVideoFrame"))
            .expect("the probe/frame shim is installed");
        assert!(shim.contains("videoWidth"));
        let id = runtime
            .call_global("__jawn_media_create", &["video".into()])
            .unwrap()
            .as_f64()
            .unwrap();
        runtime
            .call_global(
                "__jawn_media_load",
                &[id.into(), "/clip.mp4".into(), 5000.0.into()],
            )
            .unwrap();
        let probe = runtime
            .call_global("__jawn_media_probe", &[id.into()])
            .unwrap();
        let probe = probe.as_str().unwrap();
        assert!(probe.contains("\"container\":\"mp4\""), "{probe}");
        assert!(probe.contains("\"kind\":\"video\""), "{probe}");
        assert!(probe.contains("\"codec\":\"avc1\""), "{probe}");
        let frame = runtime
            .call_global(
                "__jawn_media_video_frame",
                &[id.into(), 2.0.into(), 2.0.into(), 100.0.into()],
            )
            .unwrap();
        let frame = frame.as_str().unwrap();
        assert!(frame.contains("\"width\":2"), "{frame}");
        assert!(frame.contains("\"time\":100"), "{frame}");
        let expected = crate::pins::base64_encode(
            &hub.video_frame(id as u32, 2, 2, 100).unwrap().pixels,
        );
        assert!(frame.contains(&format!("\"data\":\"{expected}\"")), "{frame}");
        assert!(runtime
            .call_global(
                "__jawn_media_video_frame",
                &[id.into(), 2000.0.into(), 2000.0.into(), 0.0.into()],
            )
            .is_err());
    }

    #[test]
    fn media_source_shim_appends_removes_and_ends() {
        let mut source = MediaSource::new(1);
        assert_eq!(source.ready_state(), "closed");
        assert_eq!(source.duration(), None);
        assert!(!source.end_of_stream(), "a closed source cannot end");
        assert!(!source.set_duration(-1.0));
        assert!(source.set_duration(12.5));
        assert_eq!(source.duration(), Some(12.5));
        assert!(source.add_source_buffer("  ").is_err());
        let buffer = source.add_source_buffer("video/mp4").unwrap();
        assert_eq!(buffer, 1);
        assert_eq!(source.ready_state(), "open");
        let audio = source.add_source_buffer("audio/mp4").unwrap();
        assert_eq!(audio, 2);
        assert_eq!(source.source_buffer_count(), 2);
        assert!(source.remove_source_buffer(audio));
        assert!(!source.remove_source_buffer(audio));
        assert_eq!(source.source_buffer_count(), 1);
        assert_eq!(source.source_buffer(buffer).unwrap().mime_type(), "video/mp4");
        assert_eq!(source.source_buffer(buffer).unwrap().mode(), "segments");
        assert!(source.set_source_buffer_mode(buffer, "sequence"));
        assert_eq!(source.source_buffer(buffer).unwrap().mode(), "sequence");
        assert!(!source.set_source_buffer_mode(buffer, "weird"));
        assert_eq!(source.buffered(buffer), Some(&[][..]));
        assert!(source.append_buffer(buffer, 1000).is_ok());
        assert_eq!(source.buffered(buffer), Some(&[(0.0, 1.0)][..]));
        assert!(source.append_buffer(buffer, 500).is_ok());
        assert_eq!(source.buffered(buffer), Some(&[(0.0, 1.5)][..]));
        assert!(source.append_buffer(buffer, 1500).is_ok());
        assert_eq!(source.buffered(buffer), Some(&[(0.0, 3.0)][..]));
        assert_eq!(source.source_buffer(buffer).unwrap().byte_count(), 3000);
        assert!(source.remove_buffer_range(buffer, 0.5, 1.5).is_ok());
        assert_eq!(
            source.buffered(buffer),
            Some(&[(0.0, 0.5), (1.5, 3.0)][..])
        );
        assert!(source.remove_buffer_range(buffer, -1.0, 1.0).is_err());
        assert!(source.remove_buffer_range(buffer, 2.0, 1.0).is_err());
        assert!(source.remove_buffer_range(buffer, 100.0, 200.0).is_ok());
        assert_eq!(
            source.buffered(buffer),
            Some(&[(0.0, 0.5), (1.5, 3.0)][..])
        );
        assert!(source.abort_buffer(buffer));
        assert_eq!(source.buffered(buffer), Some(&[][..]));
        assert_eq!(source.source_buffer(buffer).unwrap().byte_count(), 0);
        assert!(!source.abort_buffer(99));
        assert!(source.append_buffer(buffer, 2000).is_ok());
        assert_eq!(source.buffered(buffer), Some(&[(0.0, 2.0)][..]));
        assert!(source.end_of_stream());
        assert_eq!(source.ready_state(), "ended");
        assert!(!source.end_of_stream());
        assert!(source.append_buffer(buffer, 10).is_err());
        assert!(source.add_source_buffer("video/webm").is_err());

        let mut failed = MediaSource::new(2);
        let buffer = failed.add_source_buffer("video/mp4").unwrap();
        assert!(!failed.end_of_stream_with_error("unknown"));
        assert!(failed.end_of_stream_with_error("network"));
        assert_eq!(failed.ready_state(), "closed");
        assert_eq!(failed.end_error(), Some("network"));
        assert!(failed.remove_source_buffer(buffer));
        assert_eq!(failed.source_buffer_count(), 0);

        let hub = MediaHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("addSourceBuffer"))
            .expect("the MediaSource shim is installed");
        for needle in [
            "jawnosMediaSource",
            "appendBuffer",
            "endOfStream",
            "removeSourceBuffer",
            "sourceBuffers",
            "readyState",
            "__jawn_media_source_buffered",
        ] {
            assert!(shim.contains(needle), "{needle} missing from the media shim");
        }
        let source = runtime
            .call_global("__jawn_media_source_create", &[])
            .unwrap()
            .as_f64()
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_media_source_ready_state", &[source.into()])
                .unwrap(),
            JsValue::String("closed".to_string())
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_media_source_set_duration",
                    &[source.into(), 30.0.into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_media_source_duration", &[source.into()])
                .unwrap(),
            JsValue::Number(30.0)
        );
        let buffer = runtime
            .call_global(
                "__jawn_media_source_add_buffer",
                &[source.into(), "video/mp4".into()],
            )
            .unwrap()
            .as_f64()
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_media_source_ready_state", &[source.into()])
                .unwrap(),
            JsValue::String("open".to_string())
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_media_source_append",
                    &[source.into(), buffer.into(), 1000.0.into()],
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        let buffered = runtime
            .call_global(
                "__jawn_media_source_buffered",
                &[source.into(), buffer.into()],
            )
            .unwrap();
        assert_eq!(buffered.as_str().unwrap(), "[[0,1]]");
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_media_source_remove_range",
                    &[source.into(), buffer.into(), 0.25.into(), 0.75.into()],
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        let buffered = runtime
            .call_global(
                "__jawn_media_source_buffered",
                &[source.into(), buffer.into()],
            )
            .unwrap();
        assert_eq!(buffered.as_str().unwrap(), "[[0,0.25],[0.75,1]]");
        let info = runtime
            .call_global(
                "__jawn_media_source_buffer_info",
                &[source.into(), buffer.into()],
            )
            .unwrap();
        let info = info.as_str().unwrap();
        assert!(info.contains("\"mimeType\":\"video/mp4\""), "{info}");
        assert!(info.contains("\"bytes\":1000"), "{info}");
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_media_source_buffer_mode",
                    &[source.into(), buffer.into(), "sequence".into()],
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_media_source_end_of_stream",
                    &[source.into(), "".into()],
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_media_source_ready_state", &[source.into()])
                .unwrap(),
            JsValue::String("ended".to_string())
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_media_source_remove_buffer",
                    &[source.into(), buffer.into()],
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_media_source_remove", &[source.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_media_source_buffered",
                    &[source.into(), buffer.into()],
                )
                .unwrap(),
            JsValue::Null
        );
    }

    #[test]
    fn page_media_wiring_exposes_the_hub() {
        let page = Page::parse("<p>hi</p>");
        let id = page.media.create(MediaKind::Audio);
        assert_eq!(page.media.element(id).unwrap().kind, MediaKind::Audio);
        let mut runtime = RecordingRuntime::new();
        page.install_media_host_functions(&mut runtime).unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_media_state", &[(id as f64).into()])
                .unwrap()
                .as_str()
                .unwrap()
                .contains("\"state\":\"empty\""),
            true
        );
    }

    #[test]
    fn media_remaining_events_dispatch_in_order() {
        let names: Vec<&str> = [
            MediaEvent::LoadedData,
            MediaEvent::DurationChange,
            MediaEvent::CanPlayThrough,
            MediaEvent::Waiting,
            MediaEvent::Stalled,
            MediaEvent::Suspend,
            MediaEvent::Abort,
            MediaEvent::Emptied,
            MediaEvent::Progress,
        ]
        .iter()
        .map(|event| event.as_str())
        .collect();
        assert_eq!(
            names,
            vec![
                "loadeddata",
                "durationchange",
                "canplaythrough",
                "waiting",
                "stalled",
                "suspend",
                "abort",
                "emptied",
                "progress",
            ]
        );
        let mut element = MediaElement::new(MediaKind::Video);
        let loaded = element.load("/clip.mp4", 1000);
        let position = |want: MediaEvent, events: &[MediaEvent]| {
            events.iter().position(|event| *event == want).unwrap()
        };
        assert!(position(MediaEvent::LoadedData, &loaded)
            < position(MediaEvent::DurationChange, &loaded));
        assert!(position(MediaEvent::CanPlay, &loaded)
            < position(MediaEvent::CanPlayThrough, &loaded));
        assert_eq!(element.suspend(), vec![MediaEvent::Suspend]);
        assert_eq!(element.abort(), vec![MediaEvent::Abort, MediaEvent::Emptied]);
        assert_eq!(element.state, MediaState::Empty);
        assert!(element.src.is_empty());
    }

    #[test]
    fn media_default_rate_cues_and_state_json() {
        let hub = MediaHub::new();
        let id = hub.create(MediaKind::Video);
        hub.load(id, "/clip.mp4", 5000).unwrap();
        let track = hub
            .add_text_track(id, "captions", "English", "en")
            .unwrap();
        hub.add_cue(id, track, 0, 1000, "Hello").unwrap();
        hub.add_cue(id, track, 500, 1500, "World").unwrap();
        hub.add_cue(id, track, 2000, 3000, "Later").unwrap();
        assert_eq!(
            hub.active_cue_lines(id, None, 750).unwrap(),
            vec!["Hello".to_string(), "World".to_string()]
        );
        assert_eq!(
            hub.active_cue_lines(id, None, 1200).unwrap(),
            vec!["World".to_string()]
        );
        assert!(hub.active_cue_lines(id, None, 4000).unwrap().is_empty());

        hub.with_element(id, |element| element.set_default_playback_rate(200))
            .unwrap();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        let state = runtime
            .call_global("__jawn_media_state", &[(id as f64).into()])
            .unwrap();
        let state = state.as_str().unwrap();
        assert!(state.contains("\"defaultPlaybackRate\":200"), "{state}");
        let lines = runtime
            .call_global(
                "__jawn_media_active_cue_lines",
                &[(id as f64).into(), 0.0.into(), 750.0.into()],
            )
            .unwrap();
        assert_eq!(lines.as_str().unwrap(), "[\"Hello\",\"World\"]");
    }

    #[test]
    fn media_sink_frame_reports_codec_and_rate() {
        let mut element = MediaElement::new(MediaKind::Video);
        element.load("/clip.mp4", 1000);
        element.set_default_playback_rate(150);
        let frame = element.sink_frame(7);
        assert_eq!(frame.element_id, 7);
        assert_eq!(frame.codec, "avc1");
        assert_eq!(frame.default_playback_rate, 150);
        let json = frame_json(&frame);
        assert!(json.contains("\"codec\":\"avc1\""), "{json}");
        assert!(json.contains("\"defaultPlaybackRate\":150"), "{json}");
    }

    #[test]
    fn media_cue_and_event_host_functions_cross_the_seam() {
        let hub = MediaHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        let id = runtime
            .call_global("__jawn_media_create", &["video".into()])
            .unwrap()
            .as_f64()
            .unwrap();
        let loaded = runtime
            .call_global(
                "__jawn_media_load",
                &[id.into(), "/clip.mp4".into(), 2000.0.into()],
            )
            .unwrap();
        assert_eq!(
            loaded,
            JsValue::String(
                "loadstart,loadedmetadata,loadeddata,durationchange,canplay,canplaythrough".into()
            )
        );
        let track = runtime
            .call_global(
                "__jawn_media_add_track",
                &[id.into(), "captions".into(), "EN".into(), "en".into()],
            )
            .unwrap()
            .as_f64()
            .unwrap();
        runtime
            .call_global(
                "__jawn_media_add_cue",
                &[id.into(), track.into(), 0.0.into(), 1000.0.into(), "Seam".into()],
            )
            .unwrap();
        let lines = runtime
            .call_global(
                "__jawn_media_active_cue_lines",
                &[id.into(), 0.0.into(), 500.0.into()],
            )
            .unwrap();
        assert_eq!(lines, JsValue::String("[\"Seam\"]".into()));
        assert_eq!(
            runtime
                .call_global("__jawn_media_abort", &[id.into()])
                .unwrap(),
            JsValue::String("abort,emptied".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_media_suspend", &[id.into()])
                .unwrap(),
            JsValue::String("suspend".into())
        );
    }
}

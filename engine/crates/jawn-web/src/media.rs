//! HTML media element core for `jawn-web` (A7).
//!
//! `MediaElement` models the play/pause/seek/volume/playback-rate state
//! machine of `<audio>`/`<video>` and reports media events (`loadstart`,
//! `loadedmetadata`, `canplay`, `play`, `playing`, `pause`, `seeking`,
//! `seeked`, `timeupdate`, `ended`, `volumechange`, `ratechange`, `error`).
//! `MediaHub` keeps elements per page and exposes them through the
//! `__jawn_media_*` host functions and a synchronous `jawnosMedia` shim; the
//! `jawn-video`/`jawn-audio` JS shims and actual decoding/presentation plug in
//! behind this seam later.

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
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum MediaError {
    NotLoaded,
    Failed(String),
}

impl fmt::Display for MediaError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            MediaError::NotLoaded => f.write_str("media element has no loaded source"),
            MediaError::Failed(message) => write!(f, "media element failed: {message}"),
        }
    }
}

impl std::error::Error for MediaError {}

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
    pub error: Option<String>,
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
            error: None,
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
        events.push(MediaEvent::CanPlay);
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

    /// Seek to `time_ms` (clamped to the duration).
    pub fn seek(&mut self, time_ms: u64) -> Vec<MediaEvent> {
        self.current_time_ms = time_ms.min(self.duration_ms);
        self.ended = false;
        vec![MediaEvent::Seeking, MediaEvent::Seeked]
    }

    /// Advance playback by `delta_ms` wall-clock milliseconds.
    pub fn advance(&mut self, delta_ms: u64) -> Vec<MediaEvent> {
        if self.paused || self.state != MediaState::Ready || self.ended {
            return Vec::new();
        }
        let scaled = (delta_ms as u128 * self.playback_rate.max(0) as u128 / 100) as u64;
        self.current_time_ms = self.current_time_ms.saturating_add(scaled).min(self.duration_ms);
        let mut events = vec![MediaEvent::TimeUpdate];
        if self.current_time_ms >= self.duration_ms {
            self.ended = true;
            self.paused = true;
            events.push(MediaEvent::Ended);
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
}

#[derive(Debug, Default)]
struct MediaHubState {
    next_id: u32,
    elements: BTreeMap<u32, MediaElement>,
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

    pub fn seek(&self, id: u32, time_ms: u64) -> Result<Vec<MediaEvent>, MediaError> {
        self.with_element(id, |element| element.seek(time_ms))
    }

    pub fn advance(&self, id: u32, delta_ms: u64) -> Result<Vec<MediaEvent>, MediaError> {
        self.with_element(id, |element| element.advance(delta_ms))
    }

    pub fn remove(&self, id: u32) -> bool {
        self.lock().elements.remove(&id).is_some()
    }

    /// Register the `__jawn_media_*` host functions and evaluate
    /// `JAWNOS_MEDIA_SHIM_JS`.
    pub fn install_host_functions(&self, runtime: &mut dyn JsRuntime) -> Result<(), JsError> {
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_create",
            Box::new(move |args| {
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
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_load",
            Box::new(move |args| {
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
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_play",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                let events = hub
                    .play(id)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(events_string(&events)))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_pause",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                let events = hub
                    .pause(id)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(events_string(&events)))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_seek",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                let time = number_arg(args.get(1), "media seek time")?;
                let events = hub
                    .seek(id, time.max(0.0) as u64)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(events_string(&events)))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_advance",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                let delta = number_arg(args.get(1), "media advance delta")?;
                let events = hub
                    .advance(id, delta.max(0.0) as u64)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(events_string(&events)))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_set_volume",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                let percent = number_arg(args.get(1), "media volume")? as i32;
                let events = hub
                    .with_element(id, |element| element.set_volume_percent(percent))
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(events_string(&events)))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_set_muted",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                let muted = args.get(1).and_then(JsValue::as_bool).unwrap_or(false);
                let events = hub
                    .with_element(id, |element| element.set_muted(muted))
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(events_string(&events)))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_set_rate",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                let rate = number_arg(args.get(1), "media playback rate")? as i32;
                let events = hub
                    .with_element(id, |element| element.set_playback_rate(rate))
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(events_string(&events)))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_state",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                let element = hub
                    .element(id)
                    .ok_or_else(|| JsError::new("unknown media element"))?;
                Ok(JsValue::String(format!(
                    "{{\"currentTime\":{},\"duration\":{},\"paused\":{},\"ended\":{},\
                     \"volume\":{},\"muted\":{},\"playbackRate\":{},\"state\":{},\"error\":{}}}",
                    element.current_time_ms,
                    element.duration_ms,
                    element.paused,
                    element.ended,
                    element.volume_percent,
                    element.muted,
                    element.playback_rate,
                    state_quote(element.state),
                    match &element.error {
                        Some(error) => format!("\"{}\"", error.replace('"', "\\\"")),
                        None => "null".to_string(),
                    }
                )))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_media_remove",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(JsValue::Bool(hub.remove(id)))
            }),
        )?;
        runtime.eval(JAWNOS_MEDIA_SHIM_JS)?;
        Ok(())
    }
}

/// JavaScript that exposes the host functions as a synchronous helper. The
/// `jawn-video`/`jawn-audio` JS shims plug in here later.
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
      var id = __jawn_media_create(kind === undefined ? "audio" : String(kind));
      var element = {
        _id: id,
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
        load: function (src, durationMs) {
          fire(this, __jawn_media_load(this._id, String(src), Number(durationMs) || 0));
        },
        play: function () { fire(this, __jawn_media_play(this._id)); },
        pause: function () { fire(this, __jawn_media_pause(this._id)); },
        seek: function (ms) { fire(this, __jawn_media_seek(this._id, Number(ms) || 0)); },
        advance: function (ms) { fire(this, __jawn_media_advance(this._id, Number(ms) || 0)); },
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
        property: function () { return JSON.parse(String(__jawn_media_state(this._id))); }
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
      return element;
    }
  };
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

fn id_arg(value: Option<&JsValue>) -> Result<u32, JsError> {
    let number = value
        .and_then(JsValue::as_f64)
        .filter(|number| *number >= 0.0 && *number <= u32::MAX as f64)
        .ok_or_else(|| JsError::new("media id must be a non-negative number"))?;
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
                MediaEvent::CanPlay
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
        assert_eq!(element.seek(900), vec![MediaEvent::Seeking, MediaEvent::Seeked]);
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
            JsValue::String("loadstart,loadedmetadata,canplay".into())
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
}

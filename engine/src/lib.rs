//! The JawnOS audio engine.
//!
//! P1 is deliberately the part that must be right *before* a sound card is
//! involved: the datagram header peers agree on, the parameter path the control
//! thread writes and the audio thread reads, and a block graph that never
//! allocates. A null device makes all of it runnable on a machine with no audio
//! at all, which is how the suite exercises the real code (docs/studio-audio-roadmap.md).
//!
//! Real hardware is an opt-in feature (`alsa`, `jack`), so the crate has no
//! default dependency and the suite builds anywhere. The patch-cable loopback
//! reports the monitoring round trip and its honest precision.

// The `jawn-asr` command line, model-file discovery and JSON output. Always
// compiled: they need no C library, so the default suite tests them
// (docs/engine-asr.md).
// The dependency-free base (protocol, auth, session, device/monitor seams,
// WAV format, backend table) and the DSP layer (graph, effects, mixer, plan,
// reverb) live in their own small crates so an edit there recompiles that
// crate instead of the whole engine. Re-exported at the crate root so every
// `crate::proto` / `crate::graph` path below is unchanged.
pub use jawn_audio_core::{
    auth, backends, bearing, control, device, disk, monbus, params, pipewire_guard, proto, render,
    roundtrip, session, speaker_math, wav, wav_read,
};
pub use jawn_audio_dsp::{effect, graph, mixer, plan, reverb};

pub mod aec;
pub mod asr_args;
pub mod capture;
pub mod listen;
pub mod loopback;
pub mod peer;
pub mod playback;
// PCM the app pushes in for a BLE microphone (T-Watch/T-Deck). Always
// compiled: it needs no device backend, only the bounded ring in this module.
pub mod pushed;
pub mod sender;
pub mod stream;
pub mod stream_clip;
pub mod uplink;
pub mod usb_device;
pub mod zone;

#[cfg(feature = "alsa")]
pub mod alsa_device;
#[cfg(feature = "jack")]
pub mod jack_device;
#[cfg(feature = "oboe")]
pub mod oboe_device;
// Streaming ASR through the prebuilt sherpa-onnx C API. Off by default: the
// linker and the libraries are only needed by the separate `jawn-asr` binary
// (docs/engine-asr.md).
#[cfg(feature = "sherpa")]
pub mod sherpa;
// Speaker embeddings through the same prebuilt sherpa-onnx C API. Off by
// default for the same reason: only `jawn-speaker` links it (docs/voice-speaker.md).
#[cfg(feature = "sherpa")]
pub mod speaker;

pub use auth::{mac_tag, tags_match, MAC_LEN};
pub use aec::EchoCanceller;
pub use backends::{availability, Availability, BackendKind, RunReport};
pub use bearing::{
    audio_stream, is_audio_stream, Accepted, AudioBearer, AudioReceiver, BearerError,
    LinearResampler, PullReport, RecvCounters, SendCounters, WindowedSincResampler, AUDIO_MAC_LEN, AUDIO_STREAM_BASE,
    AUDIO_STREAM_LAST, DEADLINE_GUARD_FRAMES, DEFAULT_JITTER_FRAMES, DEFAULT_RESAMPLER_CAPACITY,
    MAX_DATAGRAM_LEN, MAX_FRAMES_PER_DATAGRAM,
};
pub use device::{Device, DeviceError, NullDevice};
#[cfg(feature = "oboe")]
pub use oboe_device::{run_duplex, run_roundtrip, OboeReport};
pub use disk::DiskWriter;
pub use effect::{
    Amp, Autotune, Channel, Compressor, Delay, Distortion, Effect, EffectChain, Equalizer,
    Flanger, Fuzz, InsertKind, Limiter, Maximizer, ToneStack,
};
pub use graph::{mix_mono_into_stereo, peak, GraphError, Strip};
pub use loopback::LoopbackReport;
pub use mixer::{send_order, Mixer, ParamName, ParamQueue, Track, MASTER_ORDER};
pub use monbus::{Consumer, MonitorBus, Producer};
pub use playback::{
    monitor_json, monitor_start, ClickSpec, MonitorSpec, PlayTrack, Playback, TransportClip,
    TransportControl, TransportLive, TransportPlan, TransportSource,
};
pub use params::Param;
pub use plan::{parse_plan, ChannelPlan, PlanInsert};
pub use peer::{
    decode_hello, decode_ping, decode_pong, decode_welcome, encode_hello, encode_ping, encode_pong,
    encode_welcome, latest_estimate, new_shared_estimate, parse_session_key, publish_estimate,
    Clock, ClockEstimator, ClockMaster, ClockPeer, ClockReport, ControlReply, Hello, InstantClock,
    ManualClock, Pong, ProbeError, ProbeSample, SharedEstimate, SkewedClock, Welcome, CLOCK_SESSION,
    DEFAULT_BIND, ESTIMATOR_CAPACITY, HELLO_PAYLOAD_LEN, MIN_SAMPLES, PING_INTERVAL_MS,
    PING_PAYLOAD_LEN, PONG_PAYLOAD_LEN, PONG_TIMEOUT_MS, RTT_SLACK_MS, STREAM_CLOCK_HELLO,
    STREAM_CLOCK_PING, STREAM_CLOCK_PONG, STREAM_CLOCK_WELCOME, WELCOME_PAYLOAD_LEN,
};
pub use proto::{
    decode, encode_datagram, Codec, Header, ProtoError, FLAG_CONCEALED, FLAG_DISCONTINUITY,
    HEADER_LEN, VERSION,
};
pub use roundtrip::{
    best_click, click, device_from_id, find_click, measure, ClickHit, RoundTrip, RoundTripReport,
    StreamStamp, CLICK_AMPLITUDE, CLICK_MS, CLOCK_MONOTONIC, MIN_SCORE,
};
pub use capture::{
    live_ring, start_hardware, start_source, CaptureHandle, LiveConsumer, LiveProducer, LiveSource,
    synthetic_sample, SyntheticSource, WindowReport, LIVE_RING_FRAMES,
};
pub use pushed::{PushedSource, PushError, PUSHED_RING_FRAMES};
pub use sender::{
    run_send_live, run_send_live_with_source, run_send_take, validate_live, validate_send, LiveSender,
    LiveSpec, SendSpec, SenderReport, TakeBlock, TakeSender, ValidatedLive, ValidatedSend,
};
pub use session::{align, elect, Candidate, ClockOffset, NodeId};
pub use stream::{
    MonitorControl, MonitorTap, TapSource, MONITOR_CHANNELS, MONITOR_RATE, MONITOR_RING_FRAMES,
};
pub use uplink::{
    Offer, Uplink, UplinkConfig, UplinkSource, UplinkSourceSpec, UplinkSourceStatus, UplinkStatus,
    PULL_BUFFER_FRAMES, PULL_BUFFER_MAX_MS, PULL_FRAMES, PULL_INTERVAL_MS,
};
pub use render::{
    convert, decode_wav, encode_wav, measure_true_peak, normalise, render_job, Audio, Encoding,
    Format, Normalise, NormaliseReport, PeakReport, RenderError, RenderJob, RenderQueue,
    RenderReport, TruePeakMeter,
};
pub use wav::{to_i16, WavError, WavWriter, HEADER_LEN as WAV_HEADER_LEN};
pub use usb_device::UsbReport;
pub use wav_read::{read_wav, WavAudio, WavReadError};

/// The engine build's version number: the repository `VERSION` at build time
/// (the same number the web host's update manifest is stamped with), falling
/// back to the crate version when no `VERSION` file was present.
pub const ENGINE_VERSION: &str = match option_env!("JAWNOS_ENGINE_VERSION") {
    Some(version) => version,
    None => env!("CARGO_PKG_VERSION"),
};

//! Browser-published camera sources.
//!
//! A published camera is a browser that writes raw RGBA frames to a loopback
//! TCP port. Each id in a plan's `sources` map owns one listener: the hub binds
//! `127.0.0.1:0` during `plan`, so the reply can carry `publish_ports`, and a
//! reader thread keeps the newest frame ready. [`PublishSource`] is the
//! [`Source`](crate::Source) the worker pulls: it repeats the last frame, shows
//! black before the first one, and applies the source's own geometry then its
//! insert chain before the mixer ever sees the pixels.
//!
//! The wire is one frame per write: `[u32 big-endian length][tightly packed
//! RGBA]`. The length must be `width * height * 4`; a bad length is counted and
//! discarded, not treated as fatal, so one malformed write does not kill the
//! camera.

use std::collections::BTreeMap;
use std::io::{ErrorKind, Read};
use std::net::{Ipv4Addr, TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread;
use std::time::Duration;

use crate::geometry::GeometryPlan;
use crate::plan::VideoPlan;
use crate::source::{FrameRate, Source, SourceError, SourceInfo};
use crate::{Frame, Pipeline, PixelFormat};

/// Refuse an ingest header larger than this instead of allocating for it.
const MAX_INGEST_BYTES: usize = 64 * 1024 * 1024;

/// The largest width or height a published frame may name: geometry's cap,
/// the same ceiling `serve` puts on a source (`MAX_SOURCE_DIMENSION` there).
const MAX_PUBLISH_DIMENSION: u32 = crate::geometry::MAX_DIMENSION;

/// The most pixels a published frame may carry: 67,108,864 pixels is a
/// 256 MiB RGBA frame at 4 bytes per pixel — already generous, and bounded.
/// The same ceiling `serve` puts on a source (`MAX_SOURCE_PIXELS` there).
const MAX_PUBLISH_PIXELS: u64 = 67_108_864;

/// Reject a zero or oversized dimension before a listener or a source is
/// built from it, so a programmatically built [`PublishConfig`] cannot make
/// ingest allocate `width * height * 4` for a matching header. The wording
/// matches `serve`'s source check; callers add the publish source's id.
fn validate_dimensions(width: u32, height: u32) -> Result<(), String> {
    if width == 0 || height == 0 {
        return Err("the source needs a non-zero width and height".to_string());
    }
    if width > MAX_PUBLISH_DIMENSION || height > MAX_PUBLISH_DIMENSION {
        return Err(format!(
            "the source width and height must each be at most {MAX_PUBLISH_DIMENSION} pixels (got {width}x{height})"
        ));
    }
    let pixels = u64::from(width)
        .checked_mul(u64::from(height))
        .ok_or_else(|| format!("the source dimensions {width}x{height} overflow the pixel limit"))?;
    if pixels > MAX_PUBLISH_PIXELS {
        return Err(format!(
            "the source is too large: {width}x{height} is {pixels} pixels, over the {MAX_PUBLISH_PIXELS} pixel limit"
        ));
    }
    Ok(())
}

/// How long a connected publisher may go quiet before the reader lets the
/// connection go, so a plan change can stop the thread.
const READ_TIMEOUT: Duration = Duration::from_secs(2);

/// How long a non-blocking accept waits before checking the stop flag.
const ACCEPT_POLL: Duration = Duration::from_millis(10);

/// Lock a mutex, recovering from poison: a reader thread that panicked should
/// not take the frame loop or the control surface with it.
fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    match mutex.lock() {
        Ok(guard) => guard,
        Err(poisoned) => poisoned.into_inner(),
    }
}

/// What one published camera is configured to produce.
#[derive(Clone, Debug)]
pub struct PublishConfig {
    /// The frame width the ingest validates against.
    pub width: u32,
    /// The frame height the ingest validates against.
    pub height: u32,
    /// The rate the source reports.
    pub fps: FrameRate,
    /// The per-source chain: `geometry` then `inserts`, applied before mix.
    pub plan: VideoPlan,
}

/// The id-to-config map a plan's `sources` object resolves to.
#[derive(Clone, Debug, Default)]
pub struct PublishCatalog {
    entries: BTreeMap<String, PublishConfig>,
}

impl PublishCatalog {
    /// An empty catalogue.
    pub fn new() -> Self {
        Self::default()
    }

    /// Add or replace one camera.
    ///
    /// Dimensions are checked here, before anything is stored: an oversized
    /// or zero shape is refused (in `install`'s wording) and the catalog is
    /// left unchanged, so no catalog a caller can build carries a shape
    /// ingest would allocate for unchecked. [`PublishHub::install`] still
    /// validates the whole catalog before binding or reconfiguring.
    pub fn insert(&mut self, id: impl Into<String>, config: PublishConfig) -> Result<(), String> {
        let id = id.into();
        validate_dimensions(config.width, config.height)
            .map_err(|error| format!("publish source {id:?}: {error}"))?;
        self.entries.insert(id, config);
        Ok(())
    }

    /// The configuration for `id`, if the plan names it.
    pub fn get(&self, id: &str) -> Option<&PublishConfig> {
        self.entries.get(id)
    }

    /// Every camera in id order.
    pub fn iter(&self) -> impl Iterator<Item = (&str, &PublishConfig)> {
        self.entries
            .iter()
            .map(|(id, config)| (id.as_str(), config))
    }

    /// True when the plan publishes no cameras.
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// How many cameras the plan names.
    pub fn len(&self) -> usize {
        self.entries.len()
    }
}

/// Ingest counters for one camera.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct PublishStats {
    /// Frames that validated and were stored.
    pub received: u64,
    /// Writes whose declared length did not match the configured frame.
    pub rejected: u64,
}

/// The state a reader thread and its source share.
struct SlotState {
    /// The current configuration; a new plan updates it in place.
    config: Mutex<PublishConfig>,
    /// The newest validated frame, or `None` before the first one.
    latest: Mutex<Option<Frame>>,
    /// Received and rejected counts.
    stats: Mutex<PublishStats>,
    /// Set when the slot is dropped so the reader can stop.
    stop: AtomicBool,
}

/// One bound listener. Dropping it lets its reader thread exit.
struct Slot {
    state: Arc<SlotState>,
    port: u16,
}

impl Drop for Slot {
    fn drop(&mut self) {
        self.state.stop.store(true, Ordering::SeqCst);
    }
}

impl Slot {
    /// Bind an ephemeral loopback port and start its reader.
    fn bind(id: &str, config: PublishConfig) -> Result<Self, String> {
        validate_dimensions(config.width, config.height)
            .map_err(|error| format!("publish source {id:?}: {error}"))?;
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0))
            .map_err(|error| format!("could not bind a publish listener for {id:?}: {error}"))?;
        let port = listener
            .local_addr()
            .map_err(|error| format!("could not read the publish port for {id:?}: {error}"))?
            .port();
        let state = Arc::new(SlotState {
            config: Mutex::new(config),
            latest: Mutex::new(None),
            stats: Mutex::new(PublishStats::default()),
            stop: AtomicBool::new(false),
        });
        let reader = Arc::clone(&state);
        thread::Builder::new()
            .name(format!("publish-{id}"))
            .spawn(move || accept_loop(listener, reader))
            .map_err(|error| format!("could not start the publish reader for {id:?}: {error}"))?;
        Ok(Self { state, port })
    }

    /// Adopt a newer configuration. A shape change drops a frame that no
    /// longer matches it.
    fn reconfigure(&self, config: PublishConfig) {
        let mut current = lock(&self.state.config);
        if (current.width, current.height) != (config.width, config.height) {
            *lock(&self.state.latest) = None;
        }
        *current = config;
    }
}

/// The per-id listener hub the engine owns.
pub struct PublishHub {
    slots: Mutex<BTreeMap<String, Arc<Slot>>>,
}

impl PublishHub {
    /// A hub with no listeners.
    pub fn new() -> Self {
        Self {
            slots: Mutex::new(BTreeMap::new()),
        }
    }

    /// Create or update a listener for every camera in `catalog`, dropping the
    /// ones the plan no longer names. Returns the id-to-port map for the reply.
    pub fn install(&self, catalog: &PublishCatalog) -> Result<BTreeMap<String, u16>, String> {
        // Validate the whole catalog before anything changes: a refused
        // catalog neither drops a running listener nor binds a new one, and
        // no slot is reconfigured to an unchecked shape.
        for (id, config) in catalog.iter() {
            validate_dimensions(config.width, config.height)
                .map_err(|error| format!("publish source {id:?}: {error}"))?;
        }
        let mut slots = lock(&self.slots);
        slots.retain(|id, _| catalog.get(id).is_some());
        for (id, config) in catalog.iter() {
            if let Some(slot) = slots.get(id) {
                slot.reconfigure(config.clone());
            } else {
                let slot = Arc::new(Slot::bind(id, config.clone())?);
                slots.insert(id.to_string(), slot);
            }
        }
        Ok(slots
            .iter()
            .map(|(id, slot)| (id.clone(), slot.port))
            .collect())
    }

    /// The currently bound id-to-port map, without binding anything.
    pub fn ports(&self) -> BTreeMap<String, u16> {
        lock(&self.slots)
            .iter()
            .map(|(id, slot)| (id.clone(), slot.port))
            .collect()
    }

    /// The configs the current listeners hold, for resolving a `switch`.
    pub fn catalog(&self) -> PublishCatalog {
        let mut catalog = PublishCatalog::new();
        for (id, slot) in lock(&self.slots).iter() {
            // A slot only ever holds a config `install`/`bind` validated, so
            // `insert` cannot refuse it here; its signature has no error to
            // propagate into, and a refusal would mean a slot was corrupted
            // by a path outside those gates.
            let _ = catalog.insert(id.clone(), lock(&slot.state.config).clone());
        }
        catalog
    }

    /// Open the source for `id`, or `None` when the plan does not name it.
    pub fn open(&self, id: &str) -> Option<PublishSource> {
        let slot = lock(&self.slots).get(id).cloned()?;
        Some(PublishSource::new(id.to_string(), &slot))
    }

    /// The ingest counters for `id`.
    pub fn stats(&self, id: &str) -> Option<PublishStats> {
        let slot = lock(&self.slots).get(id).cloned()?;
        let stats = *lock(&slot.state.stats);
        Some(stats)
    }
}

impl Default for PublishHub {
    fn default() -> Self {
        Self::new()
    }
}

/// Accept connections forever, letting each publisher write frames in turn.
fn accept_loop(listener: TcpListener, state: Arc<SlotState>) {
    let _ = listener.set_nonblocking(true);
    while !state.stop.load(Ordering::SeqCst) {
        match listener.accept() {
            Ok((stream, _)) => {
                let _ = stream.set_nonblocking(false);
                let _ = stream.set_nodelay(true);
                let _ = stream.set_read_timeout(Some(READ_TIMEOUT));
                read_connection(stream, &state);
            }
            Err(error) if error.kind() == ErrorKind::WouldBlock => thread::sleep(ACCEPT_POLL),
            Err(_) => break,
        }
    }
}

/// Read framed RGBA until the connection closes or the publisher goes quiet.
fn read_connection(mut stream: TcpStream, state: &SlotState) {
    loop {
        let mut header = [0u8; 4];
        if stream.read_exact(&mut header).is_err() {
            return;
        }
        let declared = u32::from_be_bytes(header) as usize;
        let (width, height) = {
            let config = lock(&state.config);
            (config.width, config.height)
        };
        let expected = (width as usize)
            .checked_mul(height as usize)
            .and_then(|pixels| pixels.checked_mul(crate::BYTES_PER_PIXEL));
        let Some(expected) = expected else {
            return;
        };
        if declared != expected {
            lock(&state.stats).rejected += 1;
            if declared > MAX_INGEST_BYTES || discard(&mut stream, declared).is_err() {
                return;
            }
            continue;
        }
        let mut data = vec![0u8; declared];
        if stream.read_exact(&mut data).is_err() {
            return;
        }
        let stride = width as usize * crate::BYTES_PER_PIXEL;
        let frame = match Frame::from_rgba(width, height, stride, 0, data) {
            Ok(frame) => frame,
            Err(_) => {
                lock(&state.stats).rejected += 1;
                continue;
            }
        };
        *lock(&state.latest) = Some(frame);
        lock(&state.stats).received += 1;
    }
}

/// Consume a rejected payload so the next frame starts on a boundary.
fn discard(stream: &mut TcpStream, mut remaining: usize) -> std::io::Result<()> {
    let mut buffer = [0u8; 8_192];
    while remaining > 0 {
        let chunk = remaining.min(buffer.len());
        stream.read_exact(&mut buffer[..chunk])?;
        remaining -= chunk;
    }
    Ok(())
}

/// One published camera as the worker's source.
pub struct PublishSource {
    /// The id the plan uses.
    id: String,
    /// The slot whose latest frame this source repeats.
    state: Arc<SlotState>,
    /// The configuration snapshot taken when the source was built.
    config: PublishConfig,
    /// The per-source geometry chain, applied first.
    geometry: Option<GeometryPlan>,
    /// The per-source insert chain, applied after geometry.
    pipeline: Pipeline,
    /// The next frame index, which sets the synthetic `pts`.
    index: u64,
    /// The shape after geometry, for `describe`.
    output: (u32, u32),
}

impl PublishSource {
    /// Wrap one slot's latest frame. The chain is built once, not per frame.
    fn new(id: String, slot: &Slot) -> Self {
        let config = lock(&slot.state.config).clone();
        let geometry = config.plan.geometry.clone();
        let output = geometry
            .as_ref()
            .and_then(|plan| plan.output_dimensions(config.width, config.height).ok())
            .unwrap_or((config.width, config.height));
        let pipeline = config.plan.pipeline();
        Self {
            id,
            state: Arc::clone(&slot.state),
            config,
            geometry,
            pipeline,
            index: 0,
            output,
        }
    }

    /// The plan id this source was opened for.
    pub fn id(&self) -> &str {
        &self.id
    }

    /// The ingest counters for this camera.
    pub fn stats(&self) -> PublishStats {
        *lock(&self.state.stats)
    }
}

impl Source for PublishSource {
    fn name(&self) -> &'static str {
        "publish"
    }

    fn next_frame(&mut self) -> Result<Option<Frame>, SourceError> {
        let pts = self.config.fps.frame_duration_ns(self.index);
        self.index = self.index.saturating_add(1);
        let mut frame = match lock(&self.state.latest).as_ref() {
            Some(latest) => latest.clone(),
            // Before the first publish the camera is black at its own size.
            None => Frame::new(self.config.width, self.config.height, pts),
        };
        frame.set_pts(pts);
        if let Some(geometry) = &self.geometry {
            frame = geometry
                .apply(frame)
                .map_err(|error| SourceError::Io(format!("publish geometry: {error}")))?;
        }
        self.pipeline.apply(&mut frame);
        Ok(Some(frame))
    }

    fn describe(&self) -> SourceInfo {
        SourceInfo {
            format: PixelFormat::Rgba8,
            width: self.output.0,
            height: self.output.1,
            fps: self.config.fps,
            frame_count: None,
        }
    }

    fn seek_to(&mut self, _pts_ns: i64) -> Result<(), SourceError> {
        Err(SourceError::InvalidConfig(
            "a publish source cannot seek".to_string(),
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Insert;
    use std::io::Write;

    fn config(width: u32, height: u32, plan: VideoPlan) -> PublishConfig {
        PublishConfig {
            width,
            height,
            fps: FrameRate::hz(10),
            plan,
        }
    }

    fn install(hub: &PublishHub, entries: &[(&str, PublishConfig)]) -> BTreeMap<String, u16> {
        let mut catalog = PublishCatalog::new();
        for (id, config) in entries {
            catalog
                .insert(*id, config.clone())
                .expect("a valid test config inserts");
        }
        hub.install(&catalog).expect("bind the test listeners")
    }

    fn send_frame(stream: &mut TcpStream, width: u32, height: u32, pixel: [u8; 4]) {
        let pixels = width as usize * height as usize;
        let length = (pixels * crate::BYTES_PER_PIXEL) as u32;
        stream.write_all(&length.to_be_bytes()).expect("header");
        let mut data = Vec::with_capacity(length as usize);
        for _ in 0..pixels {
            data.extend_from_slice(&pixel);
        }
        stream.write_all(&data).expect("pixels");
        stream.flush().expect("flush");
    }

    fn connect(port: u16) -> TcpStream {
        TcpStream::connect((Ipv4Addr::LOCALHOST, port)).expect("connect to the listener")
    }

    fn wait_for(hub: &PublishHub, id: &str, received: u64, rejected: u64) {
        for _ in 0..400 {
            if let Some(stats) = hub.stats(id) {
                if stats.received >= received && stats.rejected >= rejected {
                    return;
                }
            }
            thread::sleep(Duration::from_millis(5));
        }
        panic!(
            "timed out waiting for {id}: received {received}, rejected {rejected}, saw {:?}",
            hub.stats(id)
        );
    }

    #[test]
    fn a_listener_receives_a_known_frame_and_the_source_repeats_it() {
        let hub = PublishHub::new();
        let ports = install(&hub, &[("cam", config(2, 2, VideoPlan::new()))]);
        let mut stream = connect(ports["cam"]);
        send_frame(&mut stream, 2, 2, [10, 20, 30, 255]);
        wait_for(&hub, "cam", 1, 0);

        let mut source = hub.open("cam").expect("the plan names cam");
        assert_eq!(source.name(), "publish");
        assert_eq!(source.id(), "cam");
        let info = source.describe();
        assert_eq!((info.width, info.height), (2, 2));
        assert_eq!(info.fps, FrameRate::hz(10));

        let first = source.next_frame().expect("a frame").expect("a frame");
        assert_eq!(first.pixel(0, 0), Some([10, 20, 30, 255]));
        assert_eq!(first.pts(), 0);

        let repeated = source.next_frame().expect("a frame").expect("a frame");
        assert_eq!(repeated.pixel(1, 1), Some([10, 20, 30, 255]));
        assert!(
            repeated.pts() > first.pts(),
            "the repeat advances the clock"
        );
        assert!(source.seek_to(0).is_err(), "a publish source cannot seek");
    }

    #[test]
    fn before_the_first_frame_the_camera_is_black_at_its_own_size() {
        let hub = PublishHub::new();
        install(&hub, &[("idle", config(3, 2, VideoPlan::new()))]);
        let mut source = hub.open("idle").expect("the plan names idle");
        let frame = source.next_frame().expect("a frame").expect("a frame");
        assert_eq!((frame.width(), frame.height()), (3, 2));
        assert_eq!(frame.pixel(0, 0), Some([0, 0, 0, 0]));
        assert_eq!(source.stats().received, 0);
    }

    #[test]
    fn a_bad_frame_length_is_counted_and_the_stream_continues() {
        let hub = PublishHub::new();
        let ports = install(&hub, &[("cam", config(2, 2, VideoPlan::new()))]);
        let mut stream = connect(ports["cam"]);
        stream.write_all(&5u32.to_be_bytes()).expect("header");
        stream.write_all(&[1, 2, 3, 4, 5]).expect("payload");
        stream.flush().expect("flush");
        send_frame(&mut stream, 2, 2, [9, 8, 7, 255]);
        wait_for(&hub, "cam", 1, 1);

        let mut source = hub.open("cam").expect("the plan names cam");
        let frame = source.next_frame().expect("a frame").expect("a frame");
        assert_eq!(frame.pixel(0, 0), Some([9, 8, 7, 255]));
    }

    #[test]
    fn each_source_applies_its_own_chain_and_leaves_the_other_alone() {
        let mut lit_plan = VideoPlan::new();
        lit_plan
            .inserts
            .push(Insert::new("brightness").with_control("level", 50));

        let hub = PublishHub::new();
        let ports = install(
            &hub,
            &[
                ("lit", config(2, 2, lit_plan)),
                ("plain", config(2, 2, VideoPlan::new())),
            ],
        );
        let mut lit_stream = connect(ports["lit"]);
        let mut plain_stream = connect(ports["plain"]);
        send_frame(&mut lit_stream, 2, 2, [10, 10, 10, 255]);
        send_frame(&mut plain_stream, 2, 2, [10, 10, 10, 255]);
        wait_for(&hub, "lit", 1, 0);
        wait_for(&hub, "plain", 1, 0);

        let mut lit = hub.open("lit").expect("lit");
        let mut plain = hub.open("plain").expect("plain");
        let lit_frame = lit.next_frame().expect("a frame").expect("a frame");
        let plain_frame = plain.next_frame().expect("a frame").expect("a frame");
        assert_eq!(
            lit_frame.pixel(0, 0),
            Some([60, 60, 60, 255]),
            "the per-source brightness applies"
        );
        assert_eq!(
            plain_frame.pixel(0, 0),
            Some([10, 10, 10, 255]),
            "the other source is untouched"
        );
    }

    #[test]
    fn per_source_geometry_runs_before_the_effects() {
        let mut plan = VideoPlan::new();
        plan.geometry = Some(GeometryPlan {
            ops: vec![crate::GeometryOp::Rotate { turns: 1 }],
        });
        plan.inserts
            .push(Insert::new("brightness").with_control("level", 10));

        let hub = PublishHub::new();
        let ports = install(&hub, &[("side", config(2, 1, plan))]);
        let mut stream = connect(ports["side"]);
        send_frame(&mut stream, 2, 1, [5, 5, 5, 255]);
        wait_for(&hub, "side", 1, 0);

        let mut source = hub.open("side").expect("side");
        assert_eq!(
            (source.describe().width, source.describe().height),
            (1, 2),
            "describe follows the geometry"
        );
        let frame = source.next_frame().expect("a frame").expect("a frame");
        assert_eq!((frame.width(), frame.height()), (1, 2));
        assert_eq!(frame.pixel(0, 0), Some([15, 15, 15, 255]));
    }

    #[test]
    fn insert_refuses_an_oversized_config_and_leaves_the_catalog_unchanged() {
        // (width, height, phrase the refusal must carry): the side ceiling,
        // the pixel ceiling and zero, the same checks `serve` makes on the
        // wire, applied here to a programmatically built config.
        let mut catalog = PublishCatalog::new();
        catalog
            .insert("cam", config(2, 2, VideoPlan::new()))
            .expect("a valid config inserts");

        for (width, height, phrase) in [
            (MAX_PUBLISH_DIMENSION + 1, 1, "16384"),
            (MAX_PUBLISH_DIMENSION, 8192, "pixel limit"),
            (0, 2, "non-zero"),
        ] {
            // An oversized replacement for the existing id is refused and
            // does not clobber the stored, valid config.
            let error = catalog
                .insert("cam", config(width, height, VideoPlan::new()))
                .expect_err("insert must refuse an oversized config");
            assert!(
                error.contains(phrase),
                "the refusal names the limit ({width}x{height}): {error}"
            );
            assert!(
                error.contains("publish source"),
                "the refusal names the source: {error}"
            );
            assert_eq!(catalog.len(), 1, "no entry added for {width}x{height}");
            let stored = catalog.get("cam").expect("the valid config survives");
            assert_eq!(
                (stored.width, stored.height),
                (2, 2),
                "the refused replacement for {width}x{height} left the catalog unchanged"
            );

            // And a refused insert under a fresh id adds nothing at all.
            let error = catalog
                .insert("bad", config(width, height, VideoPlan::new()))
                .expect_err("insert must refuse an oversized config under a new id");
            assert!(
                error.contains("publish source \"bad\""),
                "the refusal names the refused id: {error}"
            );
            assert!(catalog.get("bad").is_none(), "no entry for {width}x{height}");
        }
    }

    #[test]
    fn an_oversized_publish_config_is_refused_and_binds_nothing() {
        // (width, height, phrase the refusal must carry): the side ceiling,
        // the pixel ceiling and zero, the same checks `serve` makes on the
        // wire, applied here to a programmatically built config. `insert`
        // refuses it, so the (still empty) catalog handed to `install`
        // binds nothing.
        for (width, height, phrase) in [
            (MAX_PUBLISH_DIMENSION + 1, 1, "16384"),
            (MAX_PUBLISH_DIMENSION, 8192, "pixel limit"),
            (0, 2, "non-zero"),
        ] {
            let hub = PublishHub::new();
            let mut catalog = PublishCatalog::new();
            let error = catalog
                .insert("cam", config(width, height, VideoPlan::new()))
                .expect_err("an oversized publish config must be refused at insert");
            assert!(
                error.contains(phrase),
                "the refusal names the limit ({width}x{height}): {error}"
            );
            assert!(
                hub.install(&catalog).expect("the empty catalog installs").is_empty(),
                "nothing is bound for {width}x{height}"
            );
            assert!(hub.ports().is_empty(), "nothing is bound for {width}x{height}");
            assert!(hub.stats("cam").is_none(), "no listener survives for {width}x{height}");
        }
    }

    #[test]
    fn a_normal_publish_config_is_accepted() {
        let hub = PublishHub::new();
        let ports = install(&hub, &[("cam", config(2, 2, VideoPlan::new()))]);
        assert!(ports["cam"] > 0, "a normal config binds its listener");
        assert!(hub.stats("cam").is_some(), "and its ingest counters exist");
    }

    #[test]
    fn a_refused_reinstall_leaves_the_running_listener_alone() {
        let hub = PublishHub::new();
        let ports = install(&hub, &[("cam", config(2, 2, VideoPlan::new()))]);

        // The oversized reconfiguration is refused at `insert`, so the
        // catalog still carries the running 2x2 config and reinstalling it
        // leaves the listener exactly as it was.
        let mut catalog = hub.catalog();
        assert!(
            catalog
                .insert(
                    "cam",
                    config(MAX_PUBLISH_DIMENSION + 1, 1, VideoPlan::new())
                )
                .is_err(),
            "the oversized reconfiguration is refused"
        );
        assert!(
            hub.install(&catalog).is_ok(),
            "reinstalling the unchanged catalog succeeds"
        );
        assert_eq!(
            hub.ports().get("cam"),
            Some(&ports["cam"]),
            "the running listener is neither dropped nor rebound"
        );
        assert!(hub.stats("cam").is_some(), "and it is still serving ingest");
    }
}

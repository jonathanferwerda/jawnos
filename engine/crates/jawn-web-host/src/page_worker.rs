//! Off-thread page worker for the live first-party host (job 00000947).
//!
//! The host/window thread never runs page script: it polls the window, takes
//! input and presents frames. The worker thread owns the `Page`, its
//! `JsRuntime`, the retained scene and the frame buffer. Input and eval
//! commands are a high-priority queue serviced before any pump slice; a pump
//! slice fires at most `max_callbacks_per_slice` due timer/rAF callbacks and
//! then yields, so a long pump chain cannot starve clicks or the UI thread.

use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use jawn_ui::{Cursor, FrameBuffer, InputEvent};

use crate::{
    device_sink_command, host_page_policy, select_runtime, CommandAudioSink, JsValue,
    LineRouteTransport, Page, PagePolicy, PreparedFrame, PumpProfile, SceneCache,
};

fn unix_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// Throttle a repeating pump error line (the bin's LogThrottle lives there).
struct PumpLog {
    interval_ms: u64,
    last_ms: u64,
    last_message: String,
    repeats: usize,
}

impl PumpLog {
    fn new(interval_ms: u64) -> PumpLog {
        PumpLog {
            interval_ms,
            last_ms: 0,
            last_message: String::new(),
            repeats: 0,
        }
    }

    fn record(&mut self, message: &str, now_ms: u64) -> Option<String> {
        if message == self.last_message && now_ms.saturating_sub(self.last_ms) < self.interval_ms {
            self.repeats += 1;
            return None;
        }
        let line = if self.repeats > 0 {
            format!(
                "{message} (repeated {} more time(s) since the last line)",
                self.repeats
            )
        } else {
            message.to_string()
        };
        self.last_message = message.to_string();
        self.last_ms = now_ms;
        self.repeats = 0;
        Some(line)
    }
}

/// Configuration for one page worker thread.
#[derive(Clone, Debug)]
pub struct PageWorkerConfig {
    pub html: String,
    pub url: String,
    pub runtime: String,
    pub first_party: bool,
    pub route_bridge: bool,
    pub width: u32,
    pub height: u32,
    pub now_ms: u64,
    /// Per-phase and slow-callback trace lines (job 00000946).
    pub trace: bool,
    pub trace_slow_ms: u64,
    /// Upper bound on callbacks fired in one pump slice (cooperative yield).
    pub max_callbacks_per_slice: usize,
    /// Synthetic click injection for profiling; never set in normal use.
    pub click_at: Option<(i32, i32)>,
    pub click_selector: Option<String>,
    pub click_after_ms: u64,
    pub click_every_ms: Option<u64>,
}

impl PageWorkerConfig {
    pub fn new(
        html: String,
        url: String,
        runtime: String,
        first_party: bool,
        route_bridge: bool,
        width: u32,
        height: u32,
    ) -> PageWorkerConfig {
        PageWorkerConfig {
            html,
            url,
            runtime,
            first_party,
            route_bridge,
            width,
            height,
            now_ms: unix_ms(),
            trace: false,
            trace_slow_ms: 20,
            max_callbacks_per_slice: 1,
            click_at: None,
            click_selector: None,
            click_after_ms: 2000,
            click_every_ms: None,
        }
    }
}

struct EvalRequest {
    expr: String,
    reply: std::sync::mpsc::SyncSender<Result<String, String>>,
}

struct WorkerSync {
    input: VecDeque<(InputEvent, Instant)>,
    evals: VecDeque<EvalRequest>,
    resizes: VecDeque<(u32, u32)>,
    visibility: Option<bool>,
    shutdown: bool,
    frame: Option<Arc<FrameBuffer>>,
    cursor: Option<Cursor>,
    next_wakeup_ms: Option<u64>,
    audio_running: bool,
    ready: bool,
    thread_id: Option<std::thread::ThreadId>,
    page_os_tid: Option<i64>,
    interrupt_handle: Option<Arc<AtomicBool>>,
    trace: bool,
    click_pending: Option<Instant>,
    error: Option<String>,
    #[cfg(unix)]
    wake_writer: Option<std::os::unix::net::UnixStream>,
}

impl Default for WorkerSync {
    fn default() -> WorkerSync {
        WorkerSync {
            input: VecDeque::new(),
            evals: VecDeque::new(),
            resizes: VecDeque::new(),
            visibility: None,
            shutdown: false,
            frame: None,
            cursor: None,
            next_wakeup_ms: None,
            audio_running: false,
            ready: false,
            thread_id: None,
            page_os_tid: None,
            interrupt_handle: None,
            trace: false,
            click_pending: None,
            error: None,
            #[cfg(unix)]
            wake_writer: None,
        }
    }
}

fn wake_host(sync: &mut WorkerSync) {
    #[cfg(unix)]
    if let Some(writer) = sync.wake_writer.as_mut() {
        use std::io::Write;
        let _ = writer.write(&[1u8]);
    }
}

#[cfg(target_os = "linux")]
fn current_os_tid() -> Option<i64> {
    Some(unsafe { libc::syscall(libc::SYS_gettid) } as i64)
}

#[cfg(not(target_os = "linux"))]
fn current_os_tid() -> Option<i64> {
    None
}

struct RasterJob {
    prepared: PreparedFrame,
    width: u32,
    height: u32,
}

struct RasterQueue {
    job: Option<RasterJob>,
    shutdown: bool,
    os_tid: Option<i64>,
}

/// The off-thread rasterizer (job 00000948): the page thread prepares a scene
/// snapshot and submits it; this thread paints pixels so DOM/JS/style/layout
/// stay on the page thread while the paint/raster phase runs in parallel.
#[derive(Clone)]
struct RasterHandle {
    queue: Arc<(Mutex<RasterQueue>, Condvar)>,
}

impl RasterHandle {
    fn submit(&self, prepared: PreparedFrame, width: u32, height: u32) {
        let (lock, cv) = &*self.queue;
        if let Ok(mut queue) = lock.lock() {
            queue.job = Some(RasterJob {
                prepared,
                width,
                height,
            });
            cv.notify_one();
        }
    }

    fn os_tid(&self) -> Option<i64> {
        let (lock, _) = &*self.queue;
        lock.lock().ok().and_then(|queue| queue.os_tid)
    }

    fn shutdown_signal(&self) {
        let (lock, cv) = &*self.queue;
        if let Ok(mut queue) = lock.lock() {
            queue.shutdown = true;
            cv.notify_all();
        }
    }
}

fn spawn_raster_thread(
    frames: Arc<(Mutex<WorkerSync>, Condvar)>,
) -> (RasterHandle, Option<JoinHandle<()>>) {
    let queue = Arc::new((
        Mutex::new(RasterQueue {
            job: None,
            shutdown: false,
            os_tid: None,
        }),
        Condvar::new(),
    ));
    let handle = RasterHandle {
        queue: Arc::clone(&queue),
    };
    let thread_queue = Arc::clone(&queue);
    let join = thread::Builder::new()
        .name("jawn-web-raster".to_string())
        .spawn(move || {
            let tid = current_os_tid();
            if let Ok(mut q) = thread_queue.0.lock() {
                q.os_tid = tid;
            }
            let mut frame = FrameBuffer::new(1, 1);
            loop {
                let job = {
                    let (lock, cv) = &*thread_queue;
                    let mut q = lock.lock().unwrap_or_else(|p| p.into_inner());
                    loop {
                        if let Some(job) = q.job.take() {
                            break Some(job);
                        }
                        if q.shutdown {
                            break None;
                        }
                        q = cv.wait(q).unwrap_or_else(|p| p.into_inner());
                    }
                };
                let Some(job) = job else { break };
                if frame.width() != job.width || frame.height() != job.height {
                    frame = FrameBuffer::new(job.width, job.height);
                }
                match job.prepared {
                    PreparedFrame::Full(scene) => scene.paint(&mut frame),
                    PreparedFrame::Damage { scene, damage } => {
                        scene.paint_damage(&mut frame, damage)
                    }
                }
                let snapshot = Arc::new(frame.clone());
                let (lock, cv) = &*frames;
                if let Ok(mut sync) = lock.lock() {
                    sync.frame = Some(snapshot);
                    if let Some(since) = sync.click_pending.take() {
                        if sync.trace {
                            eprintln!(
                                "jawn-web trace: click-to-frame_ms={:.1}",
                                since.elapsed().as_secs_f64() * 1000.0
                            );
                        }
                    }
                    wake_host(&mut sync);
                    cv.notify_all();
                }
            }
        })
        .ok();
    (handle, join)
}

/// Stack size for the page worker thread. The jawnjs runtime bounds the JS
/// call depth (256 frames) and the parser nesting (128); a page that reaches
/// near those budgets must fit inside this stack in debug and release builds
/// (job 00001165: the real Manager bundle's load overflowed the 2 MiB default
/// thread stack in a debug build, and a debug JS call costs ~100 KiB of Rust
/// stack across eval/call frames, so 256 frames need ~25 MiB). Only virtual
/// address space is reserved, not RSS.
pub const PAGE_THREAD_STACK_BYTES: usize = 32 * 1024 * 1024;

/// Handle to a running [`PageWorker`]. All methods are non-blocking except
/// [`PageWorker::wait_ready`] and [`PageWorker::eval`].
pub struct PageWorker {
    shared: Arc<(Mutex<WorkerSync>, Condvar)>,
    join: Option<JoinHandle<()>>,
    raster: RasterHandle,
    raster_join: Option<JoinHandle<()>>,
    /// True while the page worker is inside a rAF callback; input then sets
    /// the runtime interrupt so the frame yields to the click (job 00000968).
    raf_active: Arc<AtomicBool>,
    #[cfg(unix)]
    wake_reader: Option<std::os::unix::net::UnixStream>,
}

impl PageWorker {
    pub fn spawn(config: PageWorkerConfig) -> PageWorker {
        let shared = Arc::new((Mutex::new(WorkerSync::default()), Condvar::new()));
        #[cfg(unix)]
        let (wake_reader, wake_writer) = match std::os::unix::net::UnixStream::pair() {
            Ok((reader, writer)) => {
                let _ = reader.set_nonblocking(true);
                let _ = writer.set_nonblocking(true);
                (Some(reader), Some(writer))
            }
            Err(_) => (None, None),
        };
        {
            let (lock, _) = &*shared;
            if let Ok(mut sync) = lock.lock() {
                #[cfg(unix)]
                {
                    sync.wake_writer = wake_writer;
                }
                sync.trace = config.trace;
            }
        }
        let thread_shared = Arc::clone(&shared);
        let (raster, raster_join) = spawn_raster_thread(Arc::clone(&shared));
        let thread_raster = raster.clone();
        let raf_active = Arc::new(AtomicBool::new(false));
        let thread_raf_active = Arc::clone(&raf_active);
        let join = thread::Builder::new()
            .name("jawn-web-page".to_string())
            .stack_size(PAGE_THREAD_STACK_BYTES)
            .spawn(move || run_worker(config, thread_shared, thread_raster, thread_raf_active))
            .ok();
        PageWorker {
            shared,
            join,
            raster,
            raster_join,
            raf_active,
            #[cfg(unix)]
            wake_reader,
        }
    }

    /// The read end of the host wake pipe (Wayland `poll_extra`), if any.
    pub fn wake_fd(&self) -> Option<i32> {
        #[cfg(unix)]
        {
            use std::os::unix::io::AsRawFd;
            self.wake_reader.as_ref().map(|reader| reader.as_raw_fd())
        }
        #[cfg(not(unix))]
        {
            None
        }
    }

    /// Drain the wake pipe so the next poll blocks again.
    pub fn drain_wake(&self) {
        #[cfg(unix)]
        if let Some(mut reader) = self.wake_reader.as_ref() {
            use std::io::Read;
            let mut buf = [0u8; 64];
            while matches!(reader.read(&mut buf), Ok(n) if n > 0) {}
        }
    }

    pub fn send_input(&self, event: InputEvent) {
        let (lock, cv) = &*self.shared;
        if let Ok(mut sync) = lock.lock() {
            sync.input.push_back((event, Instant::now()));
            if self.raf_active.load(Ordering::SeqCst) {
                if let Some(handle) = sync.interrupt_handle.as_ref() {
                    handle.store(true, Ordering::SeqCst);
                }
            }
            wake_host(&mut sync);
            cv.notify_all();
        }
    }

    pub fn resize(&self, width: u32, height: u32) {
        let (lock, cv) = &*self.shared;
        if let Ok(mut sync) = lock.lock() {
            sync.resizes.push_back((width, height));
            wake_host(&mut sync);
            cv.notify_all();
        }
    }

    pub fn set_visible(&self, visible: bool) {
        let (lock, cv) = &*self.shared;
        if let Ok(mut sync) = lock.lock() {
            sync.visibility = Some(visible);
            wake_host(&mut sync);
            cv.notify_all();
        }
    }

    /// Evaluate an expression on the page worker (DOM linked) and return its
    /// string value. Used by host diagnostics and tests.
    pub fn eval(&self, expr: &str, timeout: Duration) -> Result<String, String> {
        let (tx, rx) = std::sync::mpsc::sync_channel(1);
        {
            let (lock, cv) = &*self.shared;
            let mut sync = lock.lock().map_err(|_| "page worker lock poisoned".to_string())?;
            sync.evals.push_back(EvalRequest {
                expr: expr.to_string(),
                reply: tx,
            });
            wake_host(&mut sync);
            cv.notify_all();
        }
        match rx.recv_timeout(timeout) {
            Ok(reply) => reply,
            Err(error) => Err(format!("page worker eval did not answer: {error}")),
        }
    }

    pub fn take_frame(&self) -> Option<Arc<FrameBuffer>> {
        let (lock, _) = &*self.shared;
        lock.lock().ok().and_then(|mut sync| sync.frame.take())
    }

    pub fn take_cursor(&self) -> Option<Cursor> {
        let (lock, _) = &*self.shared;
        lock.lock().ok().and_then(|mut sync| sync.cursor.take())
    }

    pub fn next_wakeup_ms(&self) -> Option<u64> {
        let (lock, _) = &*self.shared;
        lock.lock().ok().and_then(|sync| sync.next_wakeup_ms)
    }

    pub fn audio_running(&self) -> bool {
        let (lock, _) = &*self.shared;
        lock.lock().map(|sync| sync.audio_running).unwrap_or(false)
    }

    pub fn take_error(&self) -> Option<String> {
        let (lock, _) = &*self.shared;
        lock.lock().ok().and_then(|mut sync| sync.error.take())
    }

    /// The OS thread id of the page worker (always != the caller's thread).
    pub fn thread_id(&self) -> Option<std::thread::ThreadId> {
        let (lock, _) = &*self.shared;
        lock.lock().ok().and_then(|sync| sync.thread_id)
    }

    /// The Linux OS tid of the page worker thread (job 00000948 CPU probes).
    pub fn page_os_tid(&self) -> Option<i64> {
        let (lock, _) = &*self.shared;
        lock.lock().ok().and_then(|sync| sync.page_os_tid)
    }

    /// The Linux OS tid of the raster worker thread (job 00000948).
    pub fn raster_os_tid(&self) -> Option<i64> {
        self.raster.os_tid()
    }

    /// Whether the page worker is currently inside a rAF callback (preemption
    /// diagnostics, job 00000968).
    pub fn raf_active(&self) -> bool {
        self.raf_active.load(Ordering::SeqCst)
    }

    /// Whether the runtime exposed an interrupt handle for preemption.
    pub fn interrupt_ready(&self) -> bool {
        let (lock, _) = &*self.shared;
        lock.lock()
            .map(|sync| sync.interrupt_handle.is_some())
            .unwrap_or(false)
    }

    /// The current value of the runtime interrupt flag (diagnostics).
    pub fn interrupt_flag(&self) -> bool {
        let (lock, _) = &*self.shared;
        lock.lock()
            .ok()
            .and_then(|sync| {
                sync.interrupt_handle
                    .as_ref()
                    .map(|handle| handle.load(Ordering::SeqCst))
            })
            .unwrap_or(false)
    }

    /// Wait until the worker has parsed the page and produced its first frame.
    pub fn wait_ready(&self, timeout: Duration) -> Result<(), String> {
        let (lock, cv) = &*self.shared;
        let deadline = Instant::now() + timeout;
        let mut sync = lock.lock().map_err(|_| "page worker lock poisoned".to_string())?;
        loop {
            if let Some(error) = sync.error.take() {
                return Err(error);
            }
            if sync.ready {
                return Ok(());
            }
            let now = Instant::now();
            if now >= deadline {
                return Err("page worker did not become ready".to_string());
            }
            let (guard, _) = cv
                .wait_timeout(sync, deadline - now)
                .unwrap_or_else(|poison| poison.into_inner());
            sync = guard;
        }
    }

    pub fn shutdown(&mut self) {
        {
            let (lock, cv) = &*self.shared;
            if let Ok(mut sync) = lock.lock() {
                sync.shutdown = true;
                wake_host(&mut sync);
                cv.notify_all();
            }
        }
        if let Some(join) = self.join.take() {
            let _ = join.join();
        }
        self.raster.shutdown_signal();
        if let Some(join) = self.raster_join.take() {
            let _ = join.join();
        }
    }
}

impl Drop for PageWorker {
    fn drop(&mut self) {
        self.shutdown();
    }
}

fn run_worker(
    config: PageWorkerConfig,
    shared: Arc<(Mutex<WorkerSync>, Condvar)>,
    raster: RasterHandle,
    raf_active: Arc<AtomicBool>,
) {
    if let Err(error) = worker_main(&config, &shared, &raster, &raf_active) {
        let (lock, cv) = &*shared;
        if let Ok(mut sync) = lock.lock() {
            sync.error = Some(error);
            sync.ready = false;
            cv.notify_all();
        }
    }
    let (lock, cv) = &*shared;
    if let Ok(mut sync) = lock.lock() {
        sync.ready = false;
        cv.notify_all();
    }
}

fn publish_state(
    shared: &Arc<(Mutex<WorkerSync>, Condvar)>,
    page: &Page,
    frame: Option<&Arc<FrameBuffer>>,
    cursor: Option<Cursor>,
) {
    let (lock, cv) = &**shared;
    if let Ok(mut sync) = lock.lock() {
        if let Some(frame) = frame {
            sync.frame = Some(Arc::clone(frame));
        }
        if let Some(cursor) = cursor {
            sync.cursor = Some(cursor);
        }
        sync.next_wakeup_ms = page.next_wakeup_ms();
        sync.audio_running = page.audio.output_running();
        wake_host(&mut sync);
        cv.notify_all();
    }
}

fn answer_evals(page: &mut Page, js_runtime: &mut dyn crate::JsRuntime, evals: VecDeque<EvalRequest>) {
    for request in evals {
        let reply = match page.eval_with_dom(js_runtime, &request.expr) {
            Ok(JsValue::String(text)) => Ok(text),
            Ok(other) => Ok(format!("{other:?}")),
            Err(error) => Err(error.to_string()),
        };
        let _ = request.reply.send(reply);
    }
}

fn worker_main(
    config: &PageWorkerConfig,
    shared: &Arc<(Mutex<WorkerSync>, Condvar)>,
    raster: &RasterHandle,
    raf_active: &Arc<AtomicBool>,
) -> Result<(), String> {
    {
        let (lock, _) = &**shared;
        if let Ok(mut sync) = lock.lock() {
            sync.page_os_tid = current_os_tid();
        }
    }
    let mut js_runtime = match select_runtime(Some(config.runtime.as_str())) {
        Ok(runtime) => runtime,
        Err(error) => return Err(format!("{error}")),
    };
    if js_runtime.name() == "none" {
        return Err("the requested JS runtime is unavailable".to_string());
    }
    if let Some(handle) = js_runtime.interrupt_handle() {
        let (lock, _) = &**shared;
        if let Ok(mut sync) = lock.lock() {
            sync.interrupt_handle = Some(handle);
        }
    }
    let mut page = Page::parse(&config.html);
    page.set_raf_active_flag(Arc::clone(raf_active));
    let mut width = config.width;
    let mut height = config.height;
    page.set_viewport(width as i32, height as i32);
    page.set_page_url(&config.url);
    #[cfg(feature = "native-tls")]
    page.network
        .set_transport(Box::new(crate::NativeTlsTransport::default()));
    #[cfg(not(feature = "native-tls"))]
    page.network
        .set_transport(Box::new(crate::TcpTransport::default()));
    if let Some(command) = device_sink_command() {
        match CommandAudioSink::new(command) {
            Ok(sink) => page.audio.attach_device_sink(sink),
            Err(error) => eprintln!("jawn-web: audio output: cannot start the sink: {error}"),
        }
    }
    let policy: PagePolicy = host_page_policy(config.first_party);
    if config.route_bridge {
        if !config.first_party {
            return Err("the route bridge is refused for untrusted content".to_string());
        }
        let transport = LineRouteTransport::spawn_default().map_err(|error| format!("{error}"))?;
        page.install_route_bridge_with_policy(&mut *js_runtime, &policy, transport)
            .map_err(|error| error.to_string())?;
    }
    match page.run_page(&config.url, &mut *js_runtime, &policy, config.now_ms) {
        Ok(report) => {
            eprintln!(
                "jawn-web: page scripts: {} executed, {} skipped, {} failures",
                report.executed,
                report.skipped,
                report.failures.len()
            );
            for failure in &report.failures {
                eprintln!(
                    "  [{}] {}: {}",
                    failure.phase,
                    failure.location(),
                    failure.message
                );
            }
        }
        Err(error) => eprintln!("jawn-web: page run error: {error}"),
    }
    if config.trace {
        let _ = js_runtime.eval("globalThis.__jawn_trace_callbacks = true;");
    }

    let mut retained = SceneCache::new();
    let mut frame = FrameBuffer::new(width, height);
    retained.paint_frame(&mut page, width as i32, height as i32, &mut frame);
    let mut cursor = Cursor::Auto;
    let mut pointer_at: Option<(i32, i32)> = None;
    let mut visible = true;
    publish_state(shared, &page, Some(&Arc::new(frame.clone())), Some(cursor));
    {
        let (lock, cv) = &**shared;
        if let Ok(mut sync) = lock.lock() {
            sync.ready = true;
            sync.thread_id = Some(std::thread::current().id());
            wake_host(&mut sync);
            cv.notify_all();
        }
    }

    let loop_start = Instant::now();
    let mut click_scheduled_ms = config.click_after_ms;
    let mut clicks_injected = 0u64;
    let mut trace_turns = 0u64;
    let mut pump_log = PumpLog::new(10_000);
    let policy_scripts = policy.scripts.clone();

    loop {
        // Synthetic click injection (profile only).
        if (config.click_at.is_some() || config.click_selector.is_some())
            && loop_start.elapsed().as_millis() as u64 >= click_scheduled_ms
        {
            let mut point = config.click_at;
            if let Some(selector) = config.click_selector.as_deref() {
                point = None;
                let expr = format!(
                    "(function(){{var e=document.querySelector({}); if(!e) return 'none'; var r=e.getBoundingClientRect(); return r.left+','+r.top+','+r.width+','+r.height;}})()",
                    format!("{selector:?}")
                );
                match page.eval_with_dom(&mut *js_runtime, &expr) {
                    Ok(JsValue::String(text)) => {
                        let parts: Vec<f64> = text
                            .split(',')
                            .filter_map(|part| part.trim().parse::<f64>().ok())
                            .collect();
                        if parts.len() == 4 && parts[2] > 0.0 && parts[3] > 0.0 {
                            point = Some((
                                (parts[0] + parts[2] / 2.0).round() as i32,
                                (parts[1] + parts[3] / 2.0).round() as i32,
                            ));
                        } else if config.trace {
                            eprintln!("jawn-web trace: click selector {selector} -> {text:?}");
                        }
                    }
                    other => {
                        if config.trace {
                            eprintln!("jawn-web trace: click selector {selector} eval -> {other:?}");
                        }
                    }
                }
            }
            if let Some((cx, cy)) = point {
                let now = Instant::now();
                let (lock, cv) = &**shared;
                if let Ok(mut sync) = lock.lock() {
                    sync.input.push_back((
                        InputEvent::PointerButton {
                            x: cx,
                            y: cy,
                            button: jawn_ui::PointerButton::Left,
                            pressed: true,
                        },
                        now,
                    ));
                    sync.input.push_back((
                        InputEvent::PointerButton {
                            x: cx,
                            y: cy,
                            button: jawn_ui::PointerButton::Left,
                            pressed: false,
                        },
                        now,
                    ));
                    wake_host(&mut sync);
                    cv.notify_all();
                }
                clicks_injected += 1;
                if config.trace {
                    eprintln!(
                        "jawn-web trace: injected click #{} at {cx},{cy} (scheduled {click_scheduled_ms}ms)",
                        clicks_injected
                    );
                }
                click_scheduled_ms = match config.click_every_ms {
                    Some(every) if every > 0 => loop_start.elapsed().as_millis() as u64 + every,
                    _ => u64::MAX,
                };
            } else {
                click_scheduled_ms = loop_start.elapsed().as_millis() as u64 + 200;
            }
        }

        // Wait for priority work (input/evals/controls) or the next pump slice.
        let (inputs, evals, resizes, visibility, shutdown) = {
            let (lock, cv) = &**shared;
            let mut sync = lock.lock().unwrap_or_else(|poison| poison.into_inner());
            loop {
                if !sync.input.is_empty()
                    || !sync.evals.is_empty()
                    || !sync.resizes.is_empty()
                    || sync.visibility.is_some()
                    || sync.shutdown
                {
                    break;
                }
                let now = unix_ms();
                let wake = page.next_wakeup_ms();
                let audio_due = page.audio.output_running();
                if visible && (wake.map_or(false, |w| w <= now) || audio_due) {
                    break;
                }
                let mut wait = wake
                    .map(|w| Duration::from_millis(w.saturating_sub(now).max(1)))
                    .unwrap_or(Duration::from_secs(3600));
                if audio_due {
                    wait = wait.min(Duration::from_millis(20));
                }
                if (config.click_at.is_some() || config.click_selector.is_some())
                    && click_scheduled_ms != u64::MAX
                {
                    let elapsed = loop_start.elapsed().as_millis() as u64;
                    if click_scheduled_ms > elapsed {
                        wait = wait.min(Duration::from_millis(click_scheduled_ms - elapsed));
                    } else {
                        break;
                    }
                }
                let (guard, _) = cv
                    .wait_timeout(sync, wait)
                    .unwrap_or_else(|poison| poison.into_inner());
                sync = guard;
            }
            let inputs: VecDeque<_> = sync.input.drain(..).collect();
            let evals: VecDeque<_> = sync.evals.drain(..).collect();
            let resizes: VecDeque<_> = sync.resizes.drain(..).collect();
            let visibility = sync.visibility.take();
            let shutdown = sync.shutdown;
            (inputs, evals, resizes, visibility, shutdown)
        };
        if shutdown {
            break;
        }
        if let Some(visible_now) = visibility {
            visible = visible_now;
            page.set_visible(visible);
            publish_state(shared, &page, None, None);
        }
        if let Some((new_width, new_height)) = resizes.back().copied() {
            if new_width > 0 && new_height > 0 {
                width = new_width;
                height = new_height;
                page.set_viewport(width as i32, height as i32);
                if let Some(prepared) = retained.prepare_frame(&mut page, width as i32, height as i32) {
                    raster.submit(prepared, width, height);
                }
                publish_state(shared, &page, None, None);
            }
            continue;
        }

        if !inputs.is_empty() {
            if let Some(handle) = shared.0.lock().ok().and_then(|sync| sync.interrupt_handle.clone()) {
                handle.store(false, Ordering::SeqCst);
            }
            let queued_us = inputs
                .front()
                .map(|(_, queued)| queued.elapsed().as_micros() as u64)
                .unwrap_or(0);
            let is_click = inputs
                .iter()
                .any(|(event, _)| matches!(event, InputEvent::PointerButton { .. }));
            let click_since = inputs.front().map(|(_, queued)| *queued);
            let layout_start = Instant::now();
            let (w, h) = (width as i32, height as i32);
            let (document, boxes) = page.input_snapshot(w, h);
            let layout_us = layout_start.elapsed().as_micros() as u64;
            let dispatch_start = Instant::now();
            let mut handled = false;
            let mut event_us: Vec<u64> = Vec::new();
            for (event, queued) in &inputs {
                match event {
                    InputEvent::PointerMove { x, y }
                    | InputEvent::PointerButton { x, y, .. } => {
                        pointer_at = Some((*x, *y));
                    }
                    _ => {}
                }
                let event_start = Instant::now();
                page.dom.set_input_time(Some(*queued));
                handled |= page.handle_input_to_js(&mut *js_runtime, boxes.as_slice(), event);
                page.dom.set_input_time(None);
                event_us.push(event_start.elapsed().as_micros() as u64);
            }
            let dispatch_us = dispatch_start.elapsed().as_micros() as u64;
            let mut cursor_us = 0u64;
            if let Some((px, py)) = pointer_at {
                let cursor_start = Instant::now();
                let next_cursor = page.cursor_at(document.as_ref(), boxes.as_slice(), w, h, px, py);
                cursor_us = cursor_start.elapsed().as_micros() as u64;
                if next_cursor != cursor {
                    cursor = next_cursor;
                    publish_state(shared, &page, None, Some(cursor));
                }
            }
            let mut paint_us = 0u64;
            if handled || page.is_dirty() {
                if visible {
                    let paint_start = Instant::now();
                    let invalidation = page.take_invalidation();
                    if invalidation.style {
                        page.refresh_styles();
                    }
                    if let Some(prepared) = retained.prepare_frame(&mut page, w, h) {
                        if is_click {
                            if let (Some(since), Ok(mut sync)) = (click_since, shared.0.lock()) {
                                sync.click_pending = Some(since);
                            }
                        }
                        raster.submit(prepared, width, height);
                    }
                    paint_us = paint_start.elapsed().as_micros() as u64;
                    publish_state(shared, &page, None, None);
                } else {
                    let _ = page.take_invalidation();
                }
            }
            if config.trace {
                let (doc_us, boxes_us) = page.input_snapshot_breakdown();
                eprintln!(
                    "jawn-web trace: input events={} queued_us={} layout_us={} layout_recomputes={} layout_doc_us={} layout_boxes_us={} dispatch_us={} event_us={:?} cursor_us={} prepaint_us={}",
                    inputs.len(),
                    queued_us,
                    layout_us,
                    page.input_layout_recomputes(),
                    doc_us,
                    boxes_us,
                    dispatch_us,
                    event_us,
                    cursor_us,
                    paint_us
                );
            }
            if !evals.is_empty() {
                answer_evals(&mut page, &mut *js_runtime, evals);
            }
            continue;
        }

        if !evals.is_empty() {
            if let Some(handle) = shared.0.lock().ok().and_then(|sync| sync.interrupt_handle.clone()) {
                handle.store(false, Ordering::SeqCst);
            }
            answer_evals(&mut page, &mut *js_runtime, evals);
        }

        // No priority work: run one cooperative pump slice if due.
        let now_ms = unix_ms();
        let wake = page.next_wakeup_ms();
        let audio_due = page.audio.output_running();
        let page_due = visible && wake.map_or(false, |w| w <= now_ms);
        if page_due || (visible && audio_due) {
            let mut profile: Option<PumpProfile> = None;
            if page_due {
                match page.pump_page_sliced(
                    &mut *js_runtime,
                    &config.url,
                    &policy_scripts,
                    1024,
                    now_ms,
                    config.max_callbacks_per_slice.max(1),
                ) {
                    Ok((_events, _assets, turn)) => profile = Some(turn),
                    Err(error) => {
                        let message = format!("jawn-web: pump: {error}");
                        if let Some(line) = pump_log.record(&message, now_ms) {
                            eprintln!("{line}");
                        }
                    }
                }
            }
            if page.audio.output_running() {
                let frames = (page.audio.sample_rate() as usize / 50).max(64);
                if page.audio.pump_output(frames).is_none() {
                    eprintln!("jawn-web: audio output stopped (the player child exited)");
                }
            }
            let mut paint_us = 0u64;
            if page.is_dirty() && visible {
                let paint_start = Instant::now();
                let invalidation = page.take_invalidation();
                if invalidation.style {
                    page.refresh_styles();
                }
                if let Some(prepared) = retained.prepare_frame(&mut page, width as i32, height as i32) {
                    raster.submit(prepared, width, height);
                }
                paint_us = paint_start.elapsed().as_micros() as u64;
                publish_state(shared, &page, None, None);
            } else {
                publish_state(shared, &page, None, None);
            }
            if let Some(turn) = profile {
                trace_turns += 1;
                if config.trace && turn.preempted_raf != 0 {
                    eprintln!(
                        "jawn-web trace: preempted raf id={} total_ms={:.1}",
                        turn.preempted_raf,
                        turn.total_us as f64 / 1000.0
                    );
                }
                if config.trace && turn.total_us >= config.trace_slow_ms * 1000 {
                    eprintln!(
                        "jawn-web trace: pump turn={} total_ms={:.1} anim_ms={:.1} xhr_ms={:.1} ws_ms={:.1} timers_ms={:.1} timers={} raf_ms={:.1} raf={} jobs_ms={:.1} gc_ms={:.1} dynamic_ms={:.1} passes={} slow_timer={} slow_timer_ms={:.1} slow_timer_interval={} prepaint_ms={:.1} next_wakeup_ms={:?}",
                        trace_turns,
                        turn.total_us as f64 / 1000.0,
                        turn.animation_us as f64 / 1000.0,
                        turn.xhr_us as f64 / 1000.0,
                        turn.websocket_us as f64 / 1000.0,
                        turn.timers_us as f64 / 1000.0,
                        turn.timers_fired,
                        turn.raf_us as f64 / 1000.0,
                        turn.raf_fired,
                        turn.jobs_us as f64 / 1000.0,
                        turn.gc_us as f64 / 1000.0,
                        turn.dynamic_us as f64 / 1000.0,
                        turn.dynamic_passes,
                        turn.slow_timer_id,
                        turn.slow_timer_us as f64 / 1000.0,
                        turn.slow_timer_interval_ms,
                        paint_us as f64 / 1000.0,
                        page.next_wakeup_ms(),
                    );
                }
            }
            continue;
        }

        if config.trace {
            for entry in page.take_console() {
                eprintln!("jawn-web trace: console {:?} {}", entry.level, entry.message);
            }
        }
    }
    Ok(())
}

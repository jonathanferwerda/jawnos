//! Content-process session and launch plumbing for `jawn-web` (A6).
//!
//! A spawned content process opens an `IpcChannel` to the host, sends `hello`
//! and waits for `ready`, then serves host messages until `shutdown`, a crash
//! notice or EOF. The same session code serves a Unix socket pair, the
//! binary's stdin/stdout pipes or an in-memory test stream; the host side can
//! spawn a child from a `ProcessLaunch` and wrap its pipes in one channel.

use std::collections::BTreeMap;
use std::io::{self, Read, Write};
use std::process::{Child, ChildStdin, ChildStdout, ExitStatus};

use crate::encoding::{base64_decode, base64_encode};
use crate::accessibility::{build_accessibility_tree, AtspiWalker};
use crate::ipc::{IpcChannel, IpcError, IpcMessage};
use crate::policy::PagePolicy;
use crate::process::{
    ChildHealth, ProcessError, ProcessHost, ProcessId, ProcessLaunch, ProcessPolicy, ProcessState,
    ProcessSupervisor, SandboxIsolation, SandboxLimits, SandboxProfile, SiteKey,
    CONTENT_PROCESS_FLAG,
};
use crate::runtime::JsRuntime;
use crate::Page;

/// Why a content-process session stopped.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ContentProcessOutcome {
    Shutdown(String),
    Crash(String),
    Closed,
}

/// The parsed launch configuration of a content process.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ContentProcessConfig {
    pub site: SiteKey,
    pub sandbox: SandboxProfile,
    pub ipc_stdio: bool,
    pub runtime: Option<String>,
}

impl ContentProcessConfig {
    pub fn validate(&self) -> Result<(), String> {
        if self.site.origin.trim().is_empty() || self.site.profile.trim().is_empty() {
            return Err("content process needs a site origin and profile".to_string());
        }
        self.sandbox
            .validate()
            .map_err(|error| error.to_string())?;
        Ok(())
    }

    /// Validate the config and apply its sandbox limits and no-new-privs flag
    /// to this process before the session starts.
    pub fn enforce_sandbox(&self) -> Result<(), String> {
        self.validate()?;
        crate::process::enforce_sandbox_in_process(&self.sandbox)
            .map_err(|error| error.to_string())
    }
}

/// Parse the content-process command line (arguments after argv[0]). Returns
/// `Ok(None)` when `--content-process` is absent so the host binary keeps its
/// normal mode.
pub fn parse_content_process_args(
    args: &[String],
) -> Result<Option<ContentProcessConfig>, String> {
    if !args.iter().any(|arg| arg == CONTENT_PROCESS_FLAG) {
        return Ok(None);
    }
    let mut origin: Option<String> = None;
    let mut profile: Option<String> = None;
    let mut sandbox_name = "untrusted".to_string();
    let mut read_roots = Vec::new();
    let mut write_roots = Vec::new();
    let mut devices = Vec::new();
    let mut network = true;
    let mut route_bridge = true;
    let mut ipc_stdio = false;
    let mut runtime: Option<String> = None;
    let mut limits = SandboxLimits::unlimited();
    let mut isolation = SandboxIsolation {
        user: false,
        pid: false,
        mount: false,
        no_new_privs: false,
    };
    let mut index = 0;
    while index < args.len() {
        let arg = args[index].as_str();
        index += 1;
        match arg {
            CONTENT_PROCESS_FLAG => {}
            "--ipc-stdio" => ipc_stdio = true,
            "--runtime" => runtime = Some(next_value(args, &mut index, "--runtime")?),
            "--site" => origin = Some(next_value(args, &mut index, "--site")?),
            "--profile" => profile = Some(next_value(args, &mut index, "--profile")?),
            "--sandbox" => sandbox_name = next_value(args, &mut index, "--sandbox")?,
            "--no-network" => network = false,
            "--no-route-bridge" => route_bridge = false,
            "--read-root" => read_roots.push(next_value(args, &mut index, "--read-root")?),
            "--write-root" => write_roots.push(next_value(args, &mut index, "--write-root")?),
            "--device" => devices.push(next_value(args, &mut index, "--device")?),
            "--limit-memory" => {
                let value = next_value(args, &mut index, "--limit-memory")?;
                limits.max_memory_bytes = Some(parse_u64_value(&value, "--limit-memory")?);
            }
            "--limit-open-files" => {
                let value = next_value(args, &mut index, "--limit-open-files")?;
                limits.max_open_files = Some(parse_u32_value(&value, "--limit-open-files")?);
            }
            "--limit-cpu-ms" => {
                let value = next_value(args, &mut index, "--limit-cpu-ms")?;
                limits.max_cpu_ms = Some(parse_u64_value(&value, "--limit-cpu-ms")?);
            }
            "--limit-file-size" => {
                let value = next_value(args, &mut index, "--limit-file-size")?;
                limits.max_file_size_bytes = Some(parse_u64_value(&value, "--limit-file-size")?);
            }
            "--unshare-user" => isolation.user = true,
            "--unshare-pid" => isolation.pid = true,
            "--unshare-mount" => isolation.mount = true,
            "--unshare-net" => network = false,
            "--no-new-privs" => isolation.no_new_privs = true,
            other => {
                return Err(format!("unknown content-process option: {other}"));
            }
        }
    }
    let origin = origin.ok_or_else(|| "--site is required in content-process mode".to_string())?;
    let profile = profile.unwrap_or_else(|| "default".to_string());
    let config = ContentProcessConfig {
        site: SiteKey::new(origin, profile),
        sandbox: SandboxProfile {
            name: sandbox_name,
            filesystem_read_roots: read_roots,
            filesystem_write_roots: write_roots,
            network,
            devices,
            route_bridge,
            limits,
            isolation,
        },
        ipc_stdio,
        runtime,
    };
    config.validate()?;
    Ok(Some(config))
}

fn parse_u64_value(value: &str, flag: &str) -> Result<u64, String> {
    value
        .parse::<u64>()
        .map_err(|_| format!("{flag} wants a non-negative integer"))
}

fn parse_u32_value(value: &str, flag: &str) -> Result<u32, String> {
    value
        .parse::<u32>()
        .map_err(|_| format!("{flag} wants a non-negative integer"))
}

fn next_value(args: &[String], index: &mut usize, flag: &str) -> Result<String, String> {
    match args.get(*index) {
        Some(value) => {
            *index += 1;
            Ok(value.clone())
        }
        None => Err(format!("{flag} wants a value")),
    }
}

/// A duplex stdio stream for the binary's content-process mode: reads stdin
/// and writes stdout, each line framed by `IpcChannel`.
pub struct StdioStream {
    stdin: io::Stdin,
    stdout: io::Stdout,
}

impl StdioStream {
    pub fn new() -> StdioStream {
        StdioStream {
            stdin: io::stdin(),
            stdout: io::stdout(),
        }
    }
}

impl Read for StdioStream {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.stdin.read(buf)
    }
}

impl Write for StdioStream {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.stdout.write(buf)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.stdout.flush()
    }
}

/// A spawned child's stdin/stdout joined as one duplex stream for `IpcChannel`.
pub struct ChildStdio {
    stdin: ChildStdin,
    stdout: ChildStdout,
}

impl ChildStdio {
    pub fn new(stdin: ChildStdin, stdout: ChildStdout) -> ChildStdio {
        ChildStdio { stdin, stdout }
    }
}

impl Read for ChildStdio {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.stdout.read(buf)
    }
}

impl Write for ChildStdio {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.stdin.write(buf)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.stdin.flush()
    }
}

/// A spawned content process plus its line-framed IPC channel.
pub struct SpawnedContentProcess {
    pub child: Child,
    pub channel: IpcChannel<ChildStdio>,
    /// Dup of the child's stdout read end, owned so the host event loop can
    /// block on child exit (EOF/HUP) instead of polling `try_wait` on a fixed
    /// timer. The dup refers to the same pipe and closes on drop. Unix only;
    /// the timed health poll is the fallback on other platforms.
    #[cfg(unix)]
    pub exit_fd: Option<std::os::fd::OwnedFd>,
}

impl SpawnedContentProcess {
    /// Spawn a content process from `launch` (piped stdin/stdout) and wrap its
    /// pipes in an `IpcChannel`.
    pub fn spawn(launch: &ProcessLaunch) -> io::Result<SpawnedContentProcess> {
        let mut child = launch.spawn()?;
        let stdin = child.stdin.take().ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::Other,
                "content process stdin is not piped",
            )
        })?;
        let stdout = child.stdout.take().ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::Other,
                "content process stdout is not piped",
            )
        })?;
        // Dup the pipe read end before `stdout` moves into the IPC channel. The
        // dup sees the same EOF/HUP when the child exits; the host waits on it
        // alongside the window fd. A failed dup is non-fatal: `exit_fd` stays
        // None and the loop keeps the fixed timed health poll.
        #[cfg(unix)]
        let exit_fd = {
            use std::os::fd::AsFd;
            stdout.as_fd().try_clone_to_owned().ok()
        };
        Ok(SpawnedContentProcess {
            child,
            channel: IpcChannel::new(ChildStdio::new(stdin, stdout)),
            #[cfg(unix)]
            exit_fd,
        })
    }

    /// Host-side handshake: wait for `hello`, verify the site/profile, and
    /// answer `ready` with `process_id`.
    pub fn accept_handshake(
        &mut self,
        expected: &SiteKey,
        process_id: u64,
    ) -> Result<IpcMessage, IpcError> {
        self.channel.accept_handshake(expected, process_id)
    }

    pub fn send(&mut self, message: &IpcMessage) -> Result<(), IpcError> {
        self.channel.send(message)
    }

    pub fn recv(&mut self) -> Result<IpcMessage, IpcError> {
        self.channel.recv()
    }

    pub fn shutdown(&mut self, reason: &str) -> Result<(), IpcError> {
        self.channel.send(&IpcMessage::Shutdown {
            reason: reason.to_string(),
        })
    }

    pub fn try_wait(&mut self) -> io::Result<Option<ExitStatus>> {
        self.child.try_wait()
    }

    pub fn wait(&mut self) -> io::Result<ExitStatus> {
        self.child.wait()
    }

    pub fn kill(&mut self) -> io::Result<()> {
        self.child.kill()
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SurfaceInfo {
    pub window_id: u64,
    pub width: u32,
    pub height: u32,
    pub format: String,
}

struct DocumentState {
    url: String,
    html: String,
    text: String,
    width: u32,
    height: u32,
    node_count: usize,
    nonwhite_pixels: usize,
    pixels: Option<String>,
    page: Page,
}

pub struct ContentProcessSession {
    pub site: SiteKey,
    pub process_id: Option<u64>,
    handled: Vec<IpcMessage>,
    pings: u64,
    surfaces: BTreeMap<u64, SurfaceInfo>,
    frame_sequences: BTreeMap<u64, u64>,
    documents: BTreeMap<u64, DocumentState>,
    inputs: u64,
    actions: u64,
    refused_navigations: u64,
    redraws: u64,
    runtime: Option<Box<dyn JsRuntime>>,
    policy: PagePolicy,
    scripts_executed: u64,
    script_failures: u64,
    async_pumps: u64,
}

impl ContentProcessSession {
    pub fn new(site: SiteKey) -> ContentProcessSession {
        ContentProcessSession::with_runtime(site, None, PagePolicy::untrusted())
    }

    /// A session that runs page scripts under `policy` with `runtime` (None
    /// renders static documents).
    pub fn with_runtime(
        site: SiteKey,
        runtime: Option<Box<dyn JsRuntime>>,
        policy: PagePolicy,
    ) -> ContentProcessSession {
        ContentProcessSession {
            site,
            process_id: None,
            handled: Vec::new(),
            pings: 0,
            surfaces: BTreeMap::new(),
            frame_sequences: BTreeMap::new(),
            documents: BTreeMap::new(),
            inputs: 0,
            actions: 0,
            refused_navigations: 0,
            redraws: 0,
            runtime,
            policy,
            scripts_executed: 0,
            script_failures: 0,
            async_pumps: 0,
        }
    }

    /// The page policy applied to scripts in this content process.
    pub fn policy(&self) -> &PagePolicy {
        &self.policy
    }

    /// Scripts executed by the content process's runtime.
    pub fn scripts_executed(&self) -> u64 {
        self.scripts_executed
    }

    /// Scripts (or page runs) that failed in the content process.
    pub fn script_failures(&self) -> u64 {
        self.script_failures
    }

    /// `Pump` messages serviced by the content process.
    pub fn async_pumps(&self) -> u64 {
        self.async_pumps
    }

    pub fn handled(&self) -> &[IpcMessage] {
        &self.handled
    }

    pub fn take_handled(&mut self) -> Vec<IpcMessage> {
        std::mem::take(&mut self.handled)
    }

    pub fn pings(&self) -> u64 {
        self.pings
    }

    /// The windows whose surface the host has configured.
    pub fn surfaces(&self) -> Vec<&SurfaceInfo> {
        self.surfaces.values().collect()
    }

    /// The configured surface of one window.
    pub fn surface(&self, window_id: u64) -> Option<&SurfaceInfo> {
        self.surfaces.get(&window_id)
    }

    /// Host input events received by the session.
    pub fn inputs(&self) -> u64 {
        self.inputs
    }

    /// Host action events received by the session.
    pub fn actions(&self) -> u64 {
        self.actions
    }

    /// The last frame sequence emitted for a window (0 before the first frame).
    pub fn frame_sequence(&self, window_id: u64) -> u64 {
        self.frame_sequences.get(&window_id).copied().unwrap_or(0)
    }

    /// The URL of the document loaded into a window through `Navigate`.
    pub fn document_url(&self, window_id: u64) -> Option<&str> {
        self.documents.get(&window_id).map(|doc| doc.url.as_str())
    }

    /// The collapsed text content of the document loaded into a window.
    pub fn document_text(&self, window_id: u64) -> Option<&str> {
        self.documents.get(&window_id).map(|doc| doc.text.as_str())
    }

    /// Cross-site navigations refused by the site-isolation guard.
    pub fn refused_navigations(&self) -> u64 {
        self.refused_navigations
    }

    /// Documents repainted because their window surface was resized.
    pub fn redraws(&self) -> u64 {
        self.redraws
    }

    /// Metrics of the rendered document for a window:
    /// `(width, height, node_count, nonwhite_pixels)`.
    pub fn document_metrics(&self, window_id: u64) -> Option<(u32, u32, usize, usize)> {
        self.documents.get(&window_id).map(|doc| {
            (
                doc.width,
                doc.height,
                doc.node_count,
                doc.nonwhite_pixels,
            )
        })
    }

    /// Handle one host message; returns the reply to send (`ping` -> `pong`,
    /// surface/input/action -> a numbered `frame`) or `None` when the message
    /// has no reply. `serve` stops on `shutdown` and `crash`; direct callers
    /// see them recorded in `handled`.
    pub fn handle(&mut self, message: IpcMessage) -> Option<IpcMessage> {
        match &message {
            IpcMessage::Ping { id } => {
                let id = *id;
                self.pings += 1;
                self.handled.push(message);
                Some(IpcMessage::Pong { id })
            }
            IpcMessage::Surface {
                window_id,
                width,
                height,
                format,
            } => {
                let (window_id, width, height, format) =
                    (*window_id, *width, *height, format.clone());
                self.surfaces.insert(
                    window_id,
                    SurfaceInfo {
                        window_id,
                        width,
                        height,
                        format,
                    },
                );
                if width > 0 && height > 0 {
                    if let Some(previous) = self.documents.remove(&window_id) {
                        self.documents.insert(
                            window_id,
                            render_existing_document(previous, width, height),
                        );
                        self.redraws += 1;
                    }
                }
                self.handled.push(message);
                Some(self.next_frame(window_id))
            }
            IpcMessage::Input {
                window_id,
                kind,
                detail,
            } => {
                let window_id = *window_id;
                let kind = kind.clone();
                let detail = detail.clone();
                self.inputs += 1;
                self.dispatch_input_to_js(window_id, &kind, &detail);
                self.handled.push(message);
                Some(self.next_frame(window_id))
            }
            IpcMessage::Action {
                window_id,
                kind,
                target,
                value,
            } => {
                let window_id = *window_id;
                self.actions += 1;
                let applied = if kind == "accessibility" {
                    self.apply_accessibility_action(window_id, target, value)
                } else {
                    false
                };
                if applied {
                    // Re-render the window so the frame reflects the focused or
                    // activated control (job 00001428).
                    if let Some(previous) = self.documents.remove(&window_id) {
                        let (width, height) = (previous.width, previous.height);
                        self.documents.insert(
                            window_id,
                            render_existing_document(previous, width, height),
                        );
                        self.redraws += 1;
                    }
                }
                self.handled.push(message);
                Some(self.next_frame(window_id))
            }
            IpcMessage::Accessibility { window_id } => {
                let window_id = *window_id;
                let entries = self
                    .documents
                    .get(&window_id)
                    .map(|document| {
                        build_accessibility_tree(&document.page.dom)
                            .atspi_walker()
                            .to_wire()
                    })
                    .unwrap_or_default();
                self.handled.push(message);
                Some(IpcMessage::AccessibilityTree {
                    window_id,
                    entries,
                })
            }
            IpcMessage::Navigate {
                window_id,
                url,
                html,
            } => {
                let window_id = *window_id;
                if let Some(target) = SiteKey::from_url(url, &self.site.profile) {
                    if target.origin != self.site.origin {
                        self.refused_navigations += 1;
                        self.handled.push(message);
                        return Some(IpcMessage::Crash {
                            process_id: self.process_id.unwrap_or(0),
                            reason: format!(
                                "site isolation: content process for {} refused navigation to {}",
                                self.site.origin, target.origin
                            ),
                        });
                    }
                }
                let (width, height) = self
                    .surfaces
                    .get(&window_id)
                    .map(|surface| (surface.width, surface.height))
                    .filter(|(width, height)| *width > 0 && *height > 0)
                    .unwrap_or((480, 320));
                let mut page = Page::parse(html);
                // Scripts read innerWidth/innerHeight and the layout APIs; give the
                // page its surface size before run_page (job 00000447).
                page.set_viewport(width as i32, height as i32);
                // The content process owns the page's network transport; the
                // sandbox profile (network namespace / seccomp) enforces access.
                #[cfg(feature = "native-tls")]
                page.network
                    .set_transport(Box::new(crate::NativeTlsTransport::default()));
                #[cfg(not(feature = "native-tls"))]
                page.network
                    .set_transport(Box::new(crate::TcpTransport::default()));
                if let Some(runtime) = self.runtime.as_mut() {
                    let now = unix_ms();
                    match page.run_page(url, &mut **runtime, &self.policy, now) {
                        Ok(report) => {
                            self.scripts_executed += report.executed as u64;
                            self.script_failures += report.failures.len() as u64;
                        }
                        Err(_) => self.script_failures += 1,
                    }
                }
                self.documents
                    .insert(window_id, render_page(url, html, page, width, height));
                self.handled.push(message);
                Some(self.next_frame(window_id))
            }
            IpcMessage::Capture { window_id } => {
                let window_id = *window_id;
                let _ = self.pump_document(window_id, unix_ms());
                if let Some(document) = self.documents.get(&window_id) {
                    if let Some(data) = &document.pixels {
                        let sequence = self.frame_sequence(window_id);
                        let width = document.width;
                        let height = document.height;
                        let data = data.clone();
                        self.handled.push(message);
                        return Some(IpcMessage::Pixels {
                            window_id,
                            sequence,
                            width,
                            height,
                            format: "rgb24".to_string(),
                            data,
                        });
                    }
                }
                self.handled.push(message);
                Some(self.next_frame(window_id))
            }
            IpcMessage::Pump { window_id } => {
                let window_id = *window_id;
                self.async_pumps += 1;
                let (changed, next_wakeup_ms) = self.pump_document(window_id, unix_ms());
                self.handled.push(message);
                Some(IpcMessage::Pumped {
                    window_id,
                    changed,
                    next_wakeup_ms,
                })
            }
            _ => {
                self.handled.push(message);
                None
            }
        }
    }

    /// Apply a host-relayed AT-SPI action (`focus` / `activate`) to the live
    /// page DOM by snapshot handle (job 00001428).
    fn apply_accessibility_action(&mut self, window_id: u64, target: &str, value: &str) -> bool {
        let Ok(handle) = target.parse::<usize>() else {
            return false;
        };
        let Some(document) = self.documents.get_mut(&window_id) else {
            return false;
        };
        let walker = build_accessibility_tree(&document.page.dom).atspi_walker();
        match value {
            "focus" => walker.focus(&mut document.page.dom, handle),
            "activate" => walker.activate(&mut document.page.dom, handle),
            _ => false,
        }
    }

    /// Decode a host input event (kind/detail) and dispatch it to the page
    /// script when the content process has a runtime.
    fn dispatch_input_to_js(&mut self, window_id: u64, kind: &str, detail: &str) {
        let Some(event) = decode_input_event(kind, detail) else {
            return;
        };
        let (Some(runtime), Some(document)) = (
            self.runtime.as_mut(),
            self.documents.get_mut(&window_id),
        ) else {
            return;
        };
        let width = document.width as i32;
        let height = document.height as i32;
        let boxes = crate::layout_element_boxes(
            &document.page.document(),
            &document.page.stylesheet,
            width,
            height,
        );
        let handled = document
            .page
            .handle_input_to_js(&mut **runtime, &boxes, &event);
        if handled || document.page.is_dirty() {
            let invalidation = document.page.take_invalidation();
            if invalidation.style {
                document.page.refresh_styles();
            }
            refresh_document(document);
        }
    }

    /// Run due timers, animation frames and async jobs for a window's page and
    /// re-render it when it changed; returns `(changed, next_wakeup_ms)`.
    fn pump_document(&mut self, window_id: u64, now_ms: u64) -> (bool, Option<u64>) {
        let policy = self.policy.scripts.clone();
        let (Some(runtime), Some(document)) = (
            self.runtime.as_mut(),
            self.documents.get_mut(&window_id),
        ) else {
            return (false, None);
        };
        let url = document.url.clone();
        let _ = document
            .page
            .pump_page(&mut **runtime, &url, &policy, 1024, now_ms);
        let dirty = document.page.is_dirty();
        if dirty {
            let invalidation = document.page.take_invalidation();
            if invalidation.style {
                document.page.refresh_styles();
            }
            refresh_document(document);
        }
        let next = document.page.next_wakeup_ms();
        (dirty, next)
    }

    fn next_frame(&mut self, window_id: u64) -> IpcMessage {
        let sequence = self.frame_sequences.entry(window_id).or_insert(0);
        *sequence += 1;
        IpcMessage::Frame {
            window_id,
            sequence: *sequence,
            damage: None,
        }
    }

    /// Serve messages on an already-handshaked channel until shutdown, crash
    /// or EOF.
    pub fn serve<S: Read + Write>(
        &mut self,
        channel: &mut IpcChannel<S>,
    ) -> Result<ContentProcessOutcome, IpcError> {
        loop {
            let message = match channel.recv() {
                Ok(message) => message,
                Err(IpcError::Closed) => return Ok(ContentProcessOutcome::Closed),
                Err(error) => return Err(error),
            };
            let terminal = match &message {
                IpcMessage::Shutdown { reason } => {
                    Some(ContentProcessOutcome::Shutdown(reason.clone()))
                }
                IpcMessage::Crash { reason, .. } => {
                    Some(ContentProcessOutcome::Crash(reason.clone()))
                }
                _ => None,
            };
            if let Some(outcome) = terminal {
                self.handled.push(message);
                return Ok(outcome);
            }
            if let Some(reply) = self.handle(message) {
                channel.send(&reply)?;
            }
        }
    }

    /// Perform the content-process handshake on `channel` and serve until the
    /// host stops the session.
    pub fn run<S: Read + Write>(
        &mut self,
        channel: &mut IpcChannel<S>,
    ) -> Result<ContentProcessOutcome, IpcError> {
        let process_id = channel.hello(&self.site.origin, &self.site.profile)?;
        self.process_id = Some(process_id);
        self.serve(channel)
    }
}

/// Run a content-process session over the current process's stdin/stdout.
pub fn run_content_process_stdio(
    config: &ContentProcessConfig,
) -> Result<ContentProcessOutcome, IpcError> {
    let runtime = match crate::select_runtime(config.runtime.as_deref()) {
        Ok(runtime) => {
            if runtime.name() != "none" {
                eprintln!("jawn-web: content process JS runtime {}", runtime.name());
            }
            Some(runtime)
        }
        Err(error) => {
            eprintln!("jawn-web: content process runtime: {error}");
            None
        }
    };
    let policy = crate::host_page_policy(config.sandbox.name == "first-party");
    let mut channel = IpcChannel::new(StdioStream::new());
    let mut session = ContentProcessSession::with_runtime(config.site.clone(), runtime, policy);
    session.run(&mut channel)
}

/// One host-side result of servicing a live content-process window.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ContentHostStep {
    /// The child is alive (or waiting out its restart backoff).
    Healthy,
    /// The child died; the supervisor recorded the crash.
    Crashed {
        reason: String,
        next_restart_ms: Option<u64>,
    },
    /// A crashed child was relaunched and re-navigated to the window's page.
    Restarted,
}

/// The host-side result of navigating a window (same-site IPC or a content
/// process switch to another site).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WindowNavigation {
    /// Whether the window moved to a different content process.
    pub switched: bool,
    /// The process now rendering the window.
    pub process: ProcessId,
    /// The process the window was in before, when it differed.
    pub previous: Option<ProcessId>,
    /// The old process released because this window was its last view.
    pub released: Option<ProcessId>,
    /// The site the new document is isolated under.
    pub site: SiteKey,
}

/// The guest's `Pump` reply: whether the page changed and when its next
/// timer/async wakeup is due.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PumpStatus {
    pub changed: bool,
    pub next_wakeup_ms: Option<u64>,
}

/// A live host's single-window handle onto a sandboxed content process. It
/// routes the window through `ProcessHost`, spawns the guest, performs the
/// handshake, sends the window surface and document, captures the rendered
/// frame as RGB bytes and restarts the guest with the supervisor's backoff
/// after a crash.
/// A host-relayed AT-SPI action for the content process (job 00001428).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AccessibilityAction {
    /// `Component.GrabFocus` on the snapshot handle.
    Focus,
    /// `Action.DoAction` on the snapshot handle.
    Activate,
}

pub struct WindowContentHost {
    pub host: ProcessHost,
    pub window_id: u64,
    pub program: String,
    pub profile: String,
    pub width: u32,
    pub height: u32,
    pub url: String,
    pub html: String,
    pub process: Option<ProcessId>,
    pub spawned: Option<SpawnedContentProcess>,
    pub launch_override: Option<ProcessLaunch>,
    pub runtime: Option<String>,
    pub frames: u64,
    pub pumps: u64,
    pub restarts: u64,
    pub site_switches: u64,
    pub last_crash: Option<String>,
    pub last_pixels: Option<(u32, u32, Vec<u8>)>,
}

impl WindowContentHost {
    /// Open a window for an untrusted page and launch `program` as its
    /// sandboxed content process.
    pub fn open(
        window_id: u64,
        url: &str,
        html: &str,
        program: impl Into<String>,
        runtime: Option<&str>,
        width: u32,
        height: u32,
        now_ms: u64,
    ) -> Result<WindowContentHost, ProcessError> {
        let host = ProcessHost::new(
            ProcessPolicy::default(),
            ProcessSupervisor::with_backoff(3, 100, 2000).with_stability(10_000),
        );
        let mut window = WindowContentHost {
            host,
            window_id,
            program: program.into(),
            profile: "default".to_string(),
            width,
            height,
            url: url.to_string(),
            html: html.to_string(),
            process: None,
            spawned: None,
            launch_override: None,
            runtime: runtime.map(|name| name.to_string()),
            frames: 0,
            pumps: 0,
            restarts: 0,
            last_crash: None,
            last_pixels: None,
            site_switches: 0,
        };
        let process = window.host.open_view(window_id, url, window.profile.clone(), now_ms)?;
        window.process = Some(process);
        window.spawn_now(now_ms)?;
        Ok(window)
    }

    /// Open a window and spawn a caller-built launch (used by tests and by
    /// hosts that build the launch specification themselves).
    pub fn open_with_launch(
        window_id: u64,
        url: &str,
        html: &str,
        launch: ProcessLaunch,
        width: u32,
        height: u32,
        now_ms: u64,
    ) -> Result<WindowContentHost, ProcessError> {
        let host = ProcessHost::new(
            ProcessPolicy::default(),
            ProcessSupervisor::with_backoff(3, 100, 2000).with_stability(10_000),
        );
        let mut window = WindowContentHost {
            host,
            window_id,
            program: launch.program.clone(),
            profile: launch.site.profile.clone(),
            width,
            height,
            url: url.to_string(),
            html: html.to_string(),
            process: None,
            spawned: None,
            launch_override: Some(launch.clone()),
            runtime: None,
            frames: 0,
            pumps: 0,
            restarts: 0,
            last_crash: None,
            last_pixels: None,
            site_switches: 0,
        };
        let process = window.host.open_view(
            window_id,
            url,
            window.profile.clone(),
            now_ms,
        )?;
        window.process = Some(process);
        window.spawn_now(now_ms)?;
        Ok(window)
    }

    fn spawn_now(&mut self, now_ms: u64) -> Result<(), ProcessError> {
        let id = self
            .process
            .ok_or(ProcessError::UnknownProcess(ProcessId(0)))?;
        let launch = match &self.launch_override {
            Some(launch) => {
                // A caller-built launch keeps its argv, but retarget it to the
                // window's current site so a cross-site switch neither violates
                // site isolation nor speaks the old site's key.
                let mut launch = launch.clone();
                if let Some(site) = SiteKey::from_url(&self.url, self.profile.clone()) {
                    launch.site = site.clone();
                    let mut i = 0;
                    while i + 1 < launch.args.len() {
                        if launch.args[i] == "--site" {
                            launch.args[i + 1] = site.origin.clone();
                        } else if launch.args[i] == "--profile" {
                            launch.args[i + 1] = site.profile.clone();
                        }
                        i += 1;
                    }
                }
                launch
            }
            None => {
                let mut launch = self.host.launch_plan(id, self.program.clone())?;
                if let Some(runtime) = &self.runtime {
                    launch.args.push("--runtime".to_string());
                    launch.args.push(runtime.clone());
                }
                launch
            }
        };
        let mut spawned = self.host.spawn_launch(id, &launch, now_ms)?;
        self.configure(&mut spawned)?;
        self.spawned = Some(spawned);
        Ok(())
    }

    fn configure(&mut self, spawned: &mut SpawnedContentProcess) -> Result<(), ProcessError> {
        let surface = IpcMessage::Surface {
            window_id: self.window_id,
            width: self.width,
            height: self.height,
            format: "rgb24".to_string(),
        };
        spawned
            .send(&surface)
            .map_err(|error| ProcessError::LaunchFailed(error.to_string()))?;
        let reply = spawned
            .recv()
            .map_err(|error| ProcessError::LaunchFailed(error.to_string()))?;
        if let IpcMessage::Frame { .. } = reply {
            self.frames += 1;
        }
        if let Some(id) = self.process {
            let _ = self.host.ingest_message(id, &reply, 0);
        }
        let navigate = IpcMessage::Navigate {
            window_id: self.window_id,
            url: self.url.clone(),
            html: self.html.clone(),
        };
        spawned
            .send(&navigate)
            .map_err(|error| ProcessError::LaunchFailed(error.to_string()))?;
        let reply = spawned
            .recv()
            .map_err(|error| ProcessError::LaunchFailed(error.to_string()))?;
        if let IpcMessage::Frame { .. } = reply {
            self.frames += 1;
        }
        if let Some(id) = self.process {
            let _ = self.host.ingest_message(id, &reply, 0);
        }
        Ok(())
    }

    /// Navigate the window to a new page. A same-site document is sent to the
    /// live guest as a `Navigate`; a cross-site URL switches the window to a
    /// content process for the new site (`ProcessHost::navigate_view`), shuts
    /// the old guest down and spawns the new one, so no DOM, JavaScript state
    /// or rendered pixels cross the origin boundary. Returns the routing
    /// decision; a crash relaunch of the new process keeps the new site.
    pub fn navigate(
        &mut self,
        url: &str,
        html: &str,
        now_ms: u64,
    ) -> Result<WindowNavigation, ProcessError> {
        let site = SiteKey::from_url(url, self.profile.clone())
            .ok_or_else(|| ProcessError::InvalidUrl(url.to_string()))?;
        self.url = url.to_string();
        self.html = html.to_string();
        let navigation =
            self.host
                .navigate_view(self.window_id, url, self.profile.clone(), now_ms)?;
        self.process = Some(navigation.process);
        if navigation.switched {
            if let Some(spawned) = self.spawned.as_mut() {
                let _ = spawned.shutdown("cross-site navigation");
                let _ = spawned.wait();
            }
            self.spawned = None;
            // Nothing rendered under the old site is kept for the new one.
            self.last_pixels = None;
            self.site_switches += 1;
            self.spawn_now(now_ms)?;
        } else {
            self.send_navigate()?;
        }
        Ok(WindowNavigation {
            switched: navigation.switched,
            process: navigation.process,
            previous: navigation.previous,
            released: navigation.released,
            site,
        })
    }

    fn send_navigate(&mut self) -> Result<(), ProcessError> {
        let Some(spawned) = self.spawned.as_mut() else {
            return Ok(());
        };
        let navigate = IpcMessage::Navigate {
            window_id: self.window_id,
            url: self.url.clone(),
            html: self.html.clone(),
        };
        spawned
            .send(&navigate)
            .map_err(|error| ProcessError::LaunchFailed(error.to_string()))?;
        let reply = spawned
            .recv()
            .map_err(|error| ProcessError::LaunchFailed(error.to_string()))?;
        if let IpcMessage::Frame { .. } = reply {
            self.frames += 1;
        }
        if let Some(id) = self.process {
            let _ = self.host.ingest_message(id, &reply, 0);
        }
        Ok(())
    }

    /// Reconfigure the window surface after a host resize.
    pub fn resize(&mut self, width: u32, height: u32) -> Result<(), ProcessError> {
        self.width = width;
        self.height = height;
        let Some(spawned) = self.spawned.as_mut() else {
            return Ok(());
        };
        let surface = IpcMessage::Surface {
            window_id: self.window_id,
            width,
            height,
            format: "rgb24".to_string(),
        };
        spawned
            .send(&surface)
            .map_err(|error| ProcessError::LaunchFailed(error.to_string()))?;
        let reply = spawned
            .recv()
            .map_err(|error| ProcessError::LaunchFailed(error.to_string()))?;
        if let Some(id) = self.process {
            let _ = self.host.ingest_message(id, &reply, 0);
        }
        Ok(())
    }

    /// Ask the guest for the window's rendered frame as RGB24 bytes. Returns
    /// `None` when the frame is too large to ship or no child is alive.
    pub fn capture(&mut self) -> Result<Option<(u32, u32, Vec<u8>)>, ProcessError> {
        let Some(spawned) = self.spawned.as_mut() else {
            return Ok(None);
        };
        spawned
            .send(&IpcMessage::Capture {
                window_id: self.window_id,
            })
            .map_err(|error| ProcessError::LaunchFailed(error.to_string()))?;
        let reply = spawned
            .recv()
            .map_err(|error| ProcessError::LaunchFailed(error.to_string()))?;
        if let Some(id) = self.process {
            let _ = self.host.ingest_message(id, &reply, 0);
        }
        match reply {
            IpcMessage::Pixels {
                width,
                height,
                data,
                ..
            } => {
                let bytes = base64_decode(&data)
                    .map_err(|error| ProcessError::LaunchFailed(error.to_string()))?;
                self.frames += 1;
                self.last_pixels = Some((width, height, bytes));
                Ok(self.last_pixels.clone())
            }
            IpcMessage::Frame { .. } => {
                self.frames += 1;
                Ok(None)
            }
            _ => Ok(None),
        }
    }

    /// Forward a host input event to the guest.
    pub fn send_input(&mut self, kind: &str, detail: &str) -> Result<(), ProcessError> {
        let Some(spawned) = self.spawned.as_mut() else {
            return Ok(());
        };
        spawned
            .send(&IpcMessage::Input {
                window_id: self.window_id,
                kind: kind.to_string(),
                detail: detail.to_string(),
            })
            .map_err(|error| ProcessError::LaunchFailed(error.to_string()))?;
        let reply = spawned
            .recv()
            .map_err(|error| ProcessError::LaunchFailed(error.to_string()))?;
        if let Some(id) = self.process {
            let _ = self.host.ingest_message(id, &reply, 0);
        }
        Ok(())
    }

    /// Ask the guest to run due timers/async work; returns whether the page
    /// changed and its next wakeup deadline.
    pub fn pump(&mut self) -> Result<PumpStatus, ProcessError> {
        let Some(spawned) = self.spawned.as_mut() else {
            return Ok(PumpStatus {
                changed: false,
                next_wakeup_ms: None,
            });
        };
        spawned
            .send(&IpcMessage::Pump {
                window_id: self.window_id,
            })
            .map_err(|error| ProcessError::LaunchFailed(error.to_string()))?;
        let reply = spawned
            .recv()
            .map_err(|error| ProcessError::LaunchFailed(error.to_string()))?;
        if let Some(id) = self.process {
            let _ = self.host.ingest_message(id, &reply, 0);
        }
        self.pumps += 1;
        match reply {
            IpcMessage::Pumped {
                changed,
                next_wakeup_ms,
                ..
            } => Ok(PumpStatus {
                changed,
                next_wakeup_ms,
            }),
            _ => Ok(PumpStatus {
                changed: false,
                next_wakeup_ms: None,
            }),
        }
    }

    /// Forward a typed host input event to the guest.
    pub fn send_input_event(&mut self, event: &jawn_ui::InputEvent) -> Result<(), ProcessError> {
        let Some((kind, detail)) = encode_input_event(event) else {
            return Ok(());
        };
        self.send_input(&kind, &detail)
    }

    /// Ask the guest for the window page's accessibility walker (job
    /// 00001428). Returns `None` when no child is alive or the reply is not a
    /// walker.
    pub fn accessibility_walker(&mut self) -> Result<Option<AtspiWalker>, ProcessError> {
        let Some(spawned) = self.spawned.as_mut() else {
            return Ok(None);
        };
        spawned
            .send(&IpcMessage::Accessibility {
                window_id: self.window_id,
            })
            .map_err(|error| ProcessError::LaunchFailed(error.to_string()))?;
        let reply = spawned
            .recv()
            .map_err(|error| ProcessError::LaunchFailed(error.to_string()))?;
        if let Some(id) = self.process {
            let _ = self.host.ingest_message(id, &reply, 0);
        }
        match reply {
            IpcMessage::AccessibilityTree { entries, .. } => Ok(AtspiWalker::from_wire(&entries)),
            _ => Ok(None),
        }
    }

    /// Relay a screen-reader action on a snapshot handle to the guest, where
    /// the content session applies it to its live DOM (job 00001428). Returns
    /// whether the guest accepted the action.
    pub fn send_accessibility_action(
        &mut self,
        handle: usize,
        action: AccessibilityAction,
    ) -> Result<bool, ProcessError> {
        let Some(spawned) = self.spawned.as_mut() else {
            return Ok(false);
        };
        let value = match action {
            AccessibilityAction::Focus => "focus",
            AccessibilityAction::Activate => "activate",
        };
        spawned
            .send(&IpcMessage::Action {
                window_id: self.window_id,
                kind: "accessibility".to_string(),
                target: handle.to_string(),
                value: value.to_string(),
            })
            .map_err(|error| ProcessError::LaunchFailed(error.to_string()))?;
        let reply = spawned
            .recv()
            .map_err(|error| ProcessError::LaunchFailed(error.to_string()))?;
        if let Some(id) = self.process {
            let _ = self.host.ingest_message(id, &reply, 0);
        }
        Ok(matches!(reply, IpcMessage::Frame { .. }))
    }

    /// Poll child health: detect a crash (recorded by the supervisor) and,
    /// once the backoff cooldown elapses, relaunch and re-navigate the window.
    pub fn step(&mut self, now_ms: u64) -> Result<ContentHostStep, ProcessError> {
        let Some(id) = self.process else {
            return Ok(ContentHostStep::Healthy);
        };
        if let Some(spawned) = self.spawned.as_mut() {
            match self.host.check_child(id, spawned, now_ms)? {
                ChildHealth::Running => return Ok(ContentHostStep::Healthy),
                ChildHealth::Exited {
                    reason,
                    next_restart_ms,
                } => {
                    self.spawned = None;
                    self.last_crash = Some(reason.clone());
                    return Ok(ContentHostStep::Crashed {
                        reason,
                        next_restart_ms,
                    });
                }
            }
        }
        if self.host.supervisor.state(id) != Some(ProcessState::Crashed) {
            return Ok(ContentHostStep::Healthy);
        }
        match self.host.restart_due(id, now_ms)? {
            None => Ok(ContentHostStep::Healthy),
            Some(_) => {
                self.spawn_now(now_ms)?;
                self.restarts += 1;
                Ok(ContentHostStep::Restarted)
            }
        }
    }

    /// Raw fd that becomes ready (read EOF / HUP) when the live content child
    /// exits, for event-driven host polling. `None` when no child is running or
    /// on non-Unix backends (the timed health poll is then used).
    #[cfg(unix)]
    pub fn child_exit_fd(&self) -> Option<i32> {
        use std::os::fd::AsRawFd;
        self.spawned
            .as_ref()
            .and_then(|spawned| spawned.exit_fd.as_ref())
            .map(|fd| fd.as_raw_fd())
    }

    /// No waitable child-exit fd on non-Unix; the host keeps the timed poll.
    #[cfg(not(unix))]
    pub fn child_exit_fd(&self) -> Option<i32> {
        None
    }

    /// Ask the child to shut down and release the window's view.
    pub fn shutdown(&mut self) {
        if let Some(spawned) = self.spawned.as_mut() {
            let _ = spawned.shutdown("host closed");
            let _ = spawned.wait();
        }
        self.spawned = None;
        let _ = self.host.close_view_if_idle(self.window_id);
    }
}

fn unix_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|duration| duration.as_millis() as u64)
        .unwrap_or(0)
}

fn render_page(url: &str, html: &str, page: Page, width: u32, height: u32) -> DocumentState {
    let (text, node_count, nonwhite_pixels, pixels) = snapshot_page(&page, width, height);
    DocumentState {
        url: url.to_string(),
        html: html.to_string(),
        text,
        width,
        height,
        node_count,
        nonwhite_pixels,
        pixels,
        page,
    }
}

fn snapshot_page(page: &Page, width: u32, height: u32) -> (String, usize, usize, Option<String>) {
    let frame = page.frame(width as i32, height as i32);
    let mut nonwhite_pixels = 0usize;
    let mut rgb = Vec::with_capacity(width as usize * height as usize * 3);
    for y in 0..height {
        for x in 0..width {
            let pixel = frame.pixel(x as i32, y as i32);
            if pixel.r != 255 || pixel.g != 255 || pixel.b != 255 {
                nonwhite_pixels += 1;
            }
            rgb.push(pixel.r);
            rgb.push(pixel.g);
            rgb.push(pixel.b);
        }
    }
    // Ship pixels for `Capture` only when the base64 line fits the IPC bound.
    let pixels = if (rgb.len() / 3) * 4 + 4096 <= crate::ipc::MAX_IPC_LINE_BYTES {
        Some(base64_encode(&rgb))
    } else {
        None
    };
    (
        document_text_from(&page.document().children),
        page.dom.node_count(),
        nonwhite_pixels,
        pixels,
    )
}

fn refresh_document(document: &mut DocumentState) {
    let (text, node_count, nonwhite_pixels, pixels) =
        snapshot_page(&document.page, document.width, document.height);
    document.text = text;
    document.node_count = node_count;
    document.nonwhite_pixels = nonwhite_pixels;
    document.pixels = pixels;
}

fn render_existing_document(document: DocumentState, width: u32, height: u32) -> DocumentState {
    let DocumentState { url, html, page, .. } = document;
    render_page(&url, &html, page, width, height)
}

/// Encode a host input event into the `(kind, detail)` strings carried by
/// `IpcMessage::Input`. Unsupported events return `None`.
pub fn encode_input_event(event: &jawn_ui::InputEvent) -> Option<(String, String)> {
    use jawn_ui::InputEvent;
    match event {
        InputEvent::PointerMove { x, y } => Some(("pointer-move".to_string(), format!("{x},{y}"))),
        InputEvent::PointerButton {
            x,
            y,
            button,
            pressed,
        } => {
            let button = match button {
                jawn_ui::PointerButton::Left => "left".to_string(),
                jawn_ui::PointerButton::Right => "right".to_string(),
                jawn_ui::PointerButton::Middle => "middle".to_string(),
                jawn_ui::PointerButton::Other(code) => format!("other:{code}"),
            };
            Some((
                "pointer-button".to_string(),
                format!(
                    "{x},{y},{button},{}",
                    if *pressed { "true" } else { "false" }
                ),
            ))
        }
        InputEvent::PointerAxis { x, y, dx, dy } => Some((
            "pointer-axis".to_string(),
            format!("{x},{y},{dx},{dy}"),
        )),
        InputEvent::Key {
            key,
            pressed,
            modifiers,
        } => {
            let key_name = match key {
                jawn_ui::Key::Character(ch) => format!("Char{}", *ch as u32),
                other => other.name(),
            };
            Some((
                "key".to_string(),
                format!(
                    "{key_name},{},{},{},{},{}",
                    if *pressed { "true" } else { "false" },
                    if modifiers.shift { 1 } else { 0 },
                    if modifiers.ctrl { 1 } else { 0 },
                    if modifiers.alt { 1 } else { 0 },
                    if modifiers.logo { 1 } else { 0 },
                ),
            ))
        }
        InputEvent::Text { text } => Some(("text".to_string(), text.clone())),
        InputEvent::Preedit { text } => Some(("preedit".to_string(), text.clone())),
        InputEvent::Focus { focused } => Some((
            "focus".to_string(),
            if *focused { "true" } else { "false" }.to_string(),
        )),
        _ => None,
    }
}

/// Decode the `(kind, detail)` pair from `encode_input_event` back into an
/// input event.
pub fn decode_input_event(kind: &str, detail: &str) -> Option<jawn_ui::InputEvent> {
    use jawn_ui::InputEvent;
    match kind {
        "pointer-move" => {
            let (x, y) = parse_pair(detail)?;
            Some(InputEvent::PointerMove { x, y })
        }
        "pointer-button" => {
            let parts: Vec<&str> = detail.split(',').collect();
            if parts.len() != 4 {
                return None;
            }
            let x = parts[0].parse().ok()?;
            let y = parts[1].parse().ok()?;
            let button = match parts[2] {
                "left" => jawn_ui::PointerButton::Left,
                "right" => jawn_ui::PointerButton::Right,
                "middle" => jawn_ui::PointerButton::Middle,
                other => {
                    jawn_ui::PointerButton::Other(other.strip_prefix("other:")?.parse().ok()?)
                }
            };
            let pressed = parse_bool(parts[3])?;
            Some(InputEvent::PointerButton {
                x,
                y,
                button,
                pressed,
            })
        }
        "pointer-axis" => {
            let parts: Vec<&str> = detail.split(',').collect();
            if parts.len() != 4 {
                return None;
            }
            let x = parts[0].parse().ok()?;
            let y = parts[1].parse().ok()?;
            let dx = parts[2].parse().ok()?;
            let dy = parts[3].parse().ok()?;
            Some(InputEvent::PointerAxis { x, y, dx, dy })
        }
        "key" => {
            let parts: Vec<&str> = detail.split(',').collect();
            if parts.len() != 6 {
                return None;
            }
            let key = parse_key_name(parts[0])?;
            let pressed = parse_bool(parts[1])?;
            let modifiers = jawn_ui::Modifiers {
                shift: parse_flag(parts[2])?,
                ctrl: parse_flag(parts[3])?,
                alt: parse_flag(parts[4])?,
                logo: parse_flag(parts[5])?,
            };
            Some(InputEvent::Key {
                key,
                pressed,
                modifiers,
            })
        }
        "text" => Some(InputEvent::Text {
            text: detail.to_string(),
        }),
        "preedit" => Some(InputEvent::Preedit {
            text: detail.to_string(),
        }),
        "focus" => Some(InputEvent::Focus {
            focused: parse_bool(detail)?,
        }),
        _ => None,
    }
}

fn parse_bool(value: &str) -> Option<bool> {
    match value {
        "true" => Some(true),
        "false" => Some(false),
        _ => None,
    }
}

fn parse_flag(value: &str) -> Option<bool> {
    match value {
        "0" => Some(false),
        "1" => Some(true),
        _ => None,
    }
}

fn parse_pair(detail: &str) -> Option<(i32, i32)> {
    let mut parts = detail.split(',');
    let x = parts.next()?.parse().ok()?;
    let y = parts.next()?.parse().ok()?;
    if parts.next().is_some() {
        return None;
    }
    Some((x, y))
}

fn parse_key_name(name: &str) -> Option<jawn_ui::Key> {
    if let Some(code) = name.strip_prefix("Char") {
        return char::from_u32(code.parse().ok()?).map(jawn_ui::Key::Character);
    }
    let key = match name {
        "Escape" => jawn_ui::Key::Escape,
        "Enter" => jawn_ui::Key::Enter,
        "Backspace" => jawn_ui::Key::Backspace,
        "Tab" => jawn_ui::Key::Tab,
        "Space" => jawn_ui::Key::Space,
        "Left" => jawn_ui::Key::Left,
        "Right" => jawn_ui::Key::Right,
        "Up" => jawn_ui::Key::Up,
        "Down" => jawn_ui::Key::Down,
        "Home" => jawn_ui::Key::Home,
        "End" => jawn_ui::Key::End,
        "PageUp" => jawn_ui::Key::PageUp,
        "PageDown" => jawn_ui::Key::PageDown,
        other => {
            if let Some(code) = other.strip_prefix("Key") {
                jawn_ui::Key::Unknown(code.parse().ok()?)
            } else {
                let mut chars = other.chars();
                let ch = chars.next()?;
                if chars.next().is_some() {
                    return None;
                }
                jawn_ui::Key::Character(ch)
            }
        }
    };
    Some(key)
}

fn document_text_from(nodes: &[crate::html::Node]) -> String {
    fn collect(nodes: &[crate::html::Node], out: &mut String) {
        for node in nodes {
            match node {
                crate::html::Node::Text(text) => out.push_str(text),
                crate::html::Node::Element(element) => {
                    out.push(' ');
                    collect(&element.children, out);
                }
            }
        }
    }
    let mut raw = String::new();
    collect(nodes, &mut raw);
    raw.split_whitespace().collect::<Vec<_>>().join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_content_process_args_builds_site_and_sandbox() {
        let args: Vec<String> = [
            "--content-process",
            "--ipc-stdio",
            "--site",
            "https://example.test",
            "--profile",
            "work",
            "--sandbox",
            "kiosk",
            "--no-network",
            "--no-route-bridge",
            "--read-root",
            "/assets",
            "--write-root",
            "/tmp/jawn",
            "--device",
            "camera",
        ]
        .iter()
        .map(|value| value.to_string())
        .collect();
        let config = parse_content_process_args(&args).unwrap().unwrap();
        assert_eq!(
            config.site,
            SiteKey::new("https://example.test", "work")
        );
        assert_eq!(config.sandbox.name, "kiosk");
        assert!(!config.sandbox.network);
        assert!(!config.sandbox.route_bridge);
        assert_eq!(config.sandbox.filesystem_read_roots, vec!["/assets"]);
        assert_eq!(config.sandbox.filesystem_write_roots, vec!["/tmp/jawn"]);
        assert_eq!(config.sandbox.devices, vec!["camera"]);
        assert!(config.ipc_stdio);
        assert!(parse_content_process_args(&["--render".to_string()])
            .unwrap()
            .is_none());
    }

    #[test]
    fn content_process_args_round_trip_limits_and_isolation() {
        use crate::process::{ProcessId, ProcessSpec};

        let profile = SandboxProfile {
            name: "kiosk".to_string(),
            filesystem_read_roots: vec!["/assets".to_string()],
            filesystem_write_roots: vec!["/tmp/jawn".to_string()],
            network: false,
            devices: vec!["camera".to_string()],
            route_bridge: true,
            limits: SandboxLimits {
                max_memory_bytes: Some(128 * 1024 * 1024),
                max_open_files: Some(64),
                max_cpu_ms: Some(2_000),
                max_file_size_bytes: Some(8 * 1024 * 1024),
            },
            isolation: SandboxIsolation {
                user: true,
                pid: true,
                mount: false,
                no_new_privs: true,
            },
        };
        let spec = ProcessSpec {
            id: ProcessId(4),
            site: SiteKey::new("https://example.test", "work"),
            sandbox: profile.clone(),
        };
        let launch = ProcessLaunch::for_content_process("jawn-web", &spec);
        assert!(launch.args.contains(&"--limit-memory".to_string()));
        assert!(launch.args.contains(&"--limit-open-files".to_string()));
        assert!(launch.args.contains(&"--limit-cpu-ms".to_string()));
        assert!(launch.args.contains(&"--limit-file-size".to_string()));
        assert!(launch.args.contains(&"--unshare-net".to_string()));
        assert!(launch.args.contains(&"--unshare-user".to_string()));
        assert!(launch.args.contains(&"--unshare-pid".to_string()));
        assert!(launch.args.contains(&"--no-new-privs".to_string()));
        assert!(!launch.args.contains(&"--unshare-mount".to_string()));

        let parsed = parse_content_process_args(&launch.args).unwrap().unwrap();
        assert_eq!(parsed.site, spec.site);
        assert_eq!(parsed.sandbox, profile);
        assert!(parsed.ipc_stdio);
    }

    #[test]
    fn parse_content_process_args_refuses_missing_or_invalid_values() {
        assert!(parse_content_process_args(&["--content-process".to_string()]).is_err());
        let missing = parse_content_process_args(&[
            "--content-process".to_string(),
            "--site".to_string(),
        ])
        .unwrap_err();
        assert!(missing.contains("--site wants a value"), "{missing}");
        let bad_root = parse_content_process_args(&[
            "--content-process".to_string(),
            "--site".to_string(),
            "https://example.test".to_string(),
            "--read-root".to_string(),
            "relative".to_string(),
        ])
        .unwrap_err();
        assert!(bad_root.contains("sandbox"), "{bad_root}");
        let unknown = parse_content_process_args(&[
            "--content-process".to_string(),
            "--site".to_string(),
            "https://example.test".to_string(),
            "--bogus".to_string(),
        ])
        .unwrap_err();
        assert!(unknown.contains("unknown"), "{unknown}");
        let zero_limit = parse_content_process_args(&[
            "--content-process".to_string(),
            "--site".to_string(),
            "https://example.test".to_string(),
            "--limit-open-files".to_string(),
            "0".to_string(),
        ])
        .unwrap_err();
        assert!(zero_limit.contains("open-file limit"), "{zero_limit}");
    }

    #[test]
    fn handle_answers_pings_and_records_every_message() {
        let mut session = ContentProcessSession::new(SiteKey::new(
            "https://example.test",
            "default",
        ));
        assert_eq!(session.pings(), 0);
        assert_eq!(
            session.handle(IpcMessage::Ping { id: 7 }),
            Some(IpcMessage::Pong { id: 7 })
        );
        assert_eq!(session.pings(), 1);
        let input = IpcMessage::Input {
            window_id: 2,
            kind: "key".to_string(),
            detail: "Enter".to_string(),
        };
        assert_eq!(
            session.handle(input.clone()),
            Some(IpcMessage::Frame {
                window_id: 2,
                sequence: 1,
                damage: None,
            })
        );
        assert_eq!(session.inputs(), 1);
        assert_eq!(session.frame_sequence(2), 1);
        assert_eq!(
            session.handle(IpcMessage::Shutdown {
                reason: "done".to_string()
            }),
            None
        );
        assert_eq!(session.handled().len(), 3);
        assert_eq!(session.handled()[1], input);
        let taken = session.take_handled();
        assert_eq!(taken.len(), 3);
        assert!(session.handled().is_empty());
    }

    #[test]
    fn content_process_session_tracks_surfaces_and_answers_input_and_actions_with_frames() {
        let mut session = ContentProcessSession::new(SiteKey::new(
            "https://example.test",
            "default",
        ));
        assert_eq!(
            session.handle(IpcMessage::Surface {
                window_id: 3,
                width: 800,
                height: 600,
                format: "rgba8".to_string(),
            }),
            Some(IpcMessage::Frame {
                window_id: 3,
                sequence: 1,
                damage: None,
            })
        );
        let surface = session.surface(3).unwrap();
        assert_eq!(surface.width, 800);
        assert_eq!(surface.height, 600);
        assert_eq!(surface.format, "rgba8");
        assert_eq!(session.surfaces().len(), 1);
        assert_eq!(
            session.handle(IpcMessage::Input {
                window_id: 3,
                kind: "key".to_string(),
                detail: "A".to_string(),
            }),
            Some(IpcMessage::Frame {
                window_id: 3,
                sequence: 2,
                damage: None,
            })
        );
        assert_eq!(
            session.handle(IpcMessage::Action {
                window_id: 4,
                kind: "click".to_string(),
                target: "#ok".to_string(),
                value: String::new(),
            }),
            Some(IpcMessage::Frame {
                window_id: 4,
                sequence: 1,
                damage: None,
            })
        );
        assert_eq!(session.inputs(), 1);
        assert_eq!(session.actions(), 1);
        assert_eq!(session.frame_sequence(3), 2);
        assert_eq!(session.frame_sequence(4), 1);
    }

    #[test]
    fn navigate_loads_and_renders_a_document_at_the_surface_size() {
        let mut session = ContentProcessSession::new(SiteKey::new(
            "https://example.test",
            "default",
        ));
        assert!(session.document_url(7).is_none());
        assert_eq!(
            session.handle(IpcMessage::Surface {
                window_id: 7,
                width: 160,
                height: 90,
                format: "rgba8".to_string(),
            }),
            Some(IpcMessage::Frame {
                window_id: 7,
                sequence: 1,
                damage: None,
            })
        );
        let navigate = IpcMessage::Navigate {
            window_id: 7,
            url: "https://example.test/".to_string(),
            html: "<p>hello</p>".to_string(),
        };
        assert_eq!(
            session.handle(navigate.clone()),
            Some(IpcMessage::Frame {
                window_id: 7,
                sequence: 2,
                damage: None,
            })
        );
        assert_eq!(session.document_url(7), Some("https://example.test/"));
        assert_eq!(session.document_text(7), Some("hello"));
        let (width, height, nodes, nonwhite) = session.document_metrics(7).unwrap();
        assert_eq!((width, height), (160, 90));
        assert!(nodes > 0);
        assert!(nonwhite > 0, "the rendered document paints ink");
        assert_eq!(session.handled().len(), 2);
        assert_eq!(session.handled()[1], navigate);

        // Without a configured surface the default 480x320 size is used.
        assert_eq!(
            session.handle(IpcMessage::Navigate {
                window_id: 8,
                url: "https://example.test/other".to_string(),
                html: "<p>other</p>".to_string(),
            }),
            Some(IpcMessage::Frame {
                window_id: 8,
                sequence: 1,
                damage: None,
            })
        );
        let metrics = session.document_metrics(8).unwrap();
        assert_eq!((metrics.0, metrics.1), (480, 320));
    }

    #[test]
    fn resize_rerenders_the_loaded_document_at_the_new_surface_size() {
        let mut session = ContentProcessSession::new(SiteKey::new(
            "https://example.test",
            "default",
        ));
        assert_eq!(session.redraws(), 0);
        assert_eq!(
            session.handle(IpcMessage::Surface {
                window_id: 5,
                width: 120,
                height: 60,
                format: "rgba8".to_string(),
            }),
            Some(IpcMessage::Frame {
                window_id: 5,
                sequence: 1,
                damage: None,
            })
        );
        assert_eq!(
            session.handle(IpcMessage::Navigate {
                window_id: 5,
                url: "https://example.test/".to_string(),
                html: "<p>resize me</p>".to_string(),
            }),
            Some(IpcMessage::Frame {
                window_id: 5,
                sequence: 2,
                damage: None,
            })
        );
        assert_eq!(session.document_metrics(5).unwrap().0, 120);
        assert_eq!(session.redraws(), 0);

        assert_eq!(
            session.handle(IpcMessage::Surface {
                window_id: 5,
                width: 240,
                height: 80,
                format: "rgba8".to_string(),
            }),
            Some(IpcMessage::Frame {
                window_id: 5,
                sequence: 3,
                damage: None,
            })
        );
        let (width, height, nodes, nonwhite) = session.document_metrics(5).unwrap();
        assert_eq!((width, height), (240, 80));
        assert!(nodes > 0 && nonwhite > 0);
        assert_eq!(session.document_text(5), Some("resize me"));
        assert_eq!(session.redraws(), 1);

        // A zero-size surface does not repaint the document.
        session.handle(IpcMessage::Surface {
            window_id: 5,
            width: 0,
            height: 0,
            format: "rgba8".to_string(),
        });
        assert_eq!(session.redraws(), 1);
        assert_eq!(session.document_metrics(5).unwrap().0, 240);
    }

    #[test]
    fn navigate_refuses_a_cross_site_document() {
        let mut session = ContentProcessSession::new(SiteKey::new(
            "https://example.test",
            "default",
        ));
        session.process_id = Some(11);
        let cross_site = IpcMessage::Navigate {
            window_id: 3,
            url: "https://other.test/page".to_string(),
            html: "<p>secret</p>".to_string(),
        };
        let reply = session.handle(cross_site.clone()).unwrap();
        match reply {
            IpcMessage::Crash {
                process_id,
                reason,
            } => {
                assert_eq!(process_id, 11);
                assert!(reason.contains("site isolation"), "{reason}");
            }
            other => panic!("expected a crash reply, got {other:?}"),
        }
        assert_eq!(session.refused_navigations(), 1);
        assert!(session.document_url(3).is_none());
        assert_eq!(session.handled(), &[cross_site]);

        // A same-site URL or a relative URL still loads.
        assert!(matches!(
            session.handle(IpcMessage::Navigate {
                window_id: 3,
                url: "https://example.test/page".to_string(),
                html: "<p>ok</p>".to_string(),
            }),
            Some(IpcMessage::Frame { window_id: 3, .. })
        ));
        assert_eq!(session.document_text(3), Some("ok"));
        assert!(matches!(
            session.handle(IpcMessage::Navigate {
                window_id: 4,
                url: "/relative".to_string(),
                html: "<p>rel</p>".to_string(),
            }),
            Some(IpcMessage::Frame { window_id: 4, .. })
        ));
        assert_eq!(session.refused_navigations(), 1);
    }

    #[test]
    fn serve_reports_eof_on_a_closed_stream() {
        use std::io::Cursor;

        let mut session = ContentProcessSession::new(SiteKey::new(
            "https://example.test",
            "default",
        ));
        let mut channel = IpcChannel::new(Cursor::new(Vec::<u8>::new()));
        assert_eq!(
            session.serve(&mut channel).unwrap(),
            ContentProcessOutcome::Closed
        );
    }

    #[cfg(unix)]
    #[test]
    fn content_process_session_handshakes_answers_pings_and_stops_on_shutdown() {
        use std::os::unix::net::UnixStream;
        use std::thread;

        let (host_stream, child_stream) = UnixStream::pair().unwrap();
        let site = SiteKey::new("https://example.test", "default");
        let child_site = site.clone();
        let child = thread::spawn(move || {
            let mut channel = IpcChannel::new(child_stream);
            let mut session = ContentProcessSession::new(child_site);
            let outcome = session.run(&mut channel);
            let input_handled = session.handled().iter().any(|message| {
                matches!(message, IpcMessage::Input { window_id: 2, .. })
            });
            (outcome, session.process_id, session.pings(), input_handled)
        });

        let mut host = IpcChannel::new(host_stream);
        host.accept_handshake(&site, 11).unwrap();
        host.ping(4).unwrap();
        host.send(&IpcMessage::Input {
            window_id: 2,
            kind: "key".to_string(),
            detail: "Enter".to_string(),
        })
        .unwrap();
        host.send(&IpcMessage::Shutdown {
            reason: "host closed".to_string(),
        })
        .unwrap();

        let (outcome, process_id, pings, input_handled) = child.join().unwrap();
        assert_eq!(
            outcome.unwrap(),
            ContentProcessOutcome::Shutdown("host closed".to_string())
        );
        assert_eq!(process_id, Some(11));
        assert_eq!(pings, 1);
        assert!(input_handled);
    }

    #[cfg(unix)]
    #[test]
    fn spawned_process_handshakes_and_shuts_down_over_pipes() {
        let site = SiteKey::new("https://example.test", "default");
        let script = r#"printf '%s\n' '{"type":"hello","version":1,"site":"https://example.test","profile":"default"}'; read ready; read shutdown"#;
        let launch = ProcessLaunch {
            program: "/bin/sh".to_string(),
            args: vec!["-c".to_string(), script.to_string()],
            env: Vec::new(),
            working_directory: None,
            site: site.clone(),
            sandbox: SandboxProfile::untrusted(),
        };
        let mut spawned = SpawnedContentProcess::spawn(&launch).unwrap();
        let hello = spawned.accept_handshake(&site, 21).unwrap();
        assert!(matches!(hello, IpcMessage::Hello { version: 1, .. }));
        spawned.shutdown("host closed").unwrap();
        let status = spawned.wait().unwrap();
        assert!(status.success());
    }

    #[test]
    fn capture_replies_with_rgb_pixels_for_a_navigated_window() {
        let site = SiteKey::new("https://example.test", "default");
        let mut session = ContentProcessSession::new(site);
        let surface = session
            .handle(IpcMessage::Surface {
                window_id: 7,
                width: 4,
                height: 2,
                format: "rgb24".to_string(),
            })
            .unwrap();
        assert!(matches!(surface, IpcMessage::Frame { window_id: 7, .. }));
        let navigate = session
            .handle(IpcMessage::Navigate {
                window_id: 7,
                url: "https://example.test/page".to_string(),
                html: "<body style=\"margin:0\"><div style=\"width:4px;height:2px;background:#000\"></div></body>".to_string(),
            })
            .unwrap();
        assert!(matches!(navigate, IpcMessage::Frame { window_id: 7, .. }));
        let reply = session
            .handle(IpcMessage::Capture { window_id: 7 })
            .unwrap();
        match reply {
            IpcMessage::Pixels {
                window_id,
                width,
                height,
                format,
                data,
                ..
            } => {
                assert_eq!((window_id, width, height, format.as_str()), (7, 4, 2, "rgb24"));
                let bytes = crate::encoding::base64_decode(&data).unwrap();
                assert_eq!(bytes.len(), 4 * 2 * 3);
            }
            other => panic!("expected pixels, got {other:?}"),
        }
    }

    #[cfg(unix)]
    #[test]
    fn window_content_host_captures_frames_and_restarts_after_a_crash() {
        let site = SiteKey::new("https://example.test", "default");
        let script = r#"printf '%s\n' '{"type":"hello","version":1,"site":"https://example.test","profile":"default"}'
read ready
while read line; do
  case "$line" in
    *'"type":"surface"'*) printf '%s\n' '{"type":"frame","windowId":1,"sequence":1}' ;;
    *'"type":"navigate"'*) printf '%s\n' '{"type":"frame","windowId":1,"sequence":2}' ;;
    *'"type":"capture"'*) printf '%s\n' '{"type":"pixels","windowId":1,"sequence":2,"width":2,"height":1,"format":"rgb24","data":"////////"}'; exit 7 ;;
    *'"type":"input"'*) printf '%s\n' '{"type":"frame","windowId":1,"sequence":3}' ;;
  esac
done"#;
        let launch = ProcessLaunch {
            program: "/bin/sh".to_string(),
            args: vec!["-c".to_string(), script.to_string()],
            env: Vec::new(),
            working_directory: None,
            site: site.clone(),
            sandbox: SandboxProfile::untrusted(),
        };
        let mut host = WindowContentHost::open_with_launch(
            1,
            "https://example.test/page",
            "<p>hello</p>",
            launch,
            2,
            1,
            100,
        )
        .unwrap();
        let pixels = host.capture().unwrap().unwrap();
        assert_eq!((pixels.0, pixels.1), (2, 1));
        assert_eq!(pixels.2, vec![255, 255, 255, 255, 255, 255]);
        // The script exits 7 right after replying; poll briefly for the exit.
        let mut crash = None;
        for _ in 0..100 {
            match host.step(200).unwrap() {
                ContentHostStep::Crashed {
                    reason,
                    next_restart_ms,
                } => {
                    crash = Some((reason, next_restart_ms));
                    break;
                }
                _ => std::thread::sleep(std::time::Duration::from_millis(10)),
            }
        }
        let (reason, next_restart_ms) = crash.expect("guest should crash after capture");
        assert!(reason.contains("status 7"), "{reason}");
        assert_eq!(next_restart_ms, Some(300));
        assert_eq!(host.step(250).unwrap(), ContentHostStep::Healthy);
        assert_eq!(host.step(320).unwrap(), ContentHostStep::Restarted);
        assert_eq!(host.restarts, 1);
        let again = host.capture().unwrap().unwrap();
        assert_eq!((again.0, again.1), (2, 1));
        host.shutdown();
    }

    #[test]
    fn parse_content_process_args_reads_optional_runtime() {
        let args: Vec<String> = [
            "--content-process",
            "--ipc-stdio",
            "--site",
            "https://example.test",
            "--profile",
            "work",
            "--runtime",
            "jawnjs",
        ]
        .iter()
        .map(|value| value.to_string())
        .collect();
        let config = parse_content_process_args(&args).unwrap().unwrap();
        assert_eq!(config.runtime.as_deref(), Some("jawnjs"));
        let plain: Vec<String> = [
            "--content-process",
            "--ipc-stdio",
            "--site",
            "https://example.test",
        ]
        .iter()
        .map(|value| value.to_string())
        .collect();
        let config = parse_content_process_args(&plain).unwrap().unwrap();
        assert_eq!(config.runtime, None);
    }

    #[test]
    fn content_process_session_defaults_to_an_untrusted_policy() {
        let session = ContentProcessSession::new(SiteKey::new("https://example.test", "default"));
        assert!(!session.policy().allows_route_bridge());
        assert_eq!(session.scripts_executed(), 0);
        assert_eq!(session.script_failures(), 0);
    }

    #[cfg(feature = "jawnjs")]
    #[test]
    fn content_process_runs_page_scripts_and_renders_the_mutated_dom() {
        let site = SiteKey::new("https://example.test", "default");
        let runtime = crate::select_runtime(Some("jawnjs")).unwrap();
        let policy = crate::host_page_policy(false);
        let mut session = ContentProcessSession::with_runtime(site, Some(runtime), policy);
        let surface = session
            .handle(IpcMessage::Surface {
                window_id: 3,
                width: 64,
                height: 32,
                format: "rgb24".to_string(),
            })
            .unwrap();
        assert!(matches!(surface, IpcMessage::Frame { window_id: 3, .. }));
        let html = "<body><div id=\"out\">before</div><script>document.getElementById('out').textContent = 'after';</script></body>";
        let reply = session
            .handle(IpcMessage::Navigate {
                window_id: 3,
                url: "https://example.test/page".to_string(),
                html: html.to_string(),
            })
            .unwrap();
        assert!(matches!(reply, IpcMessage::Frame { window_id: 3, .. }));
        assert!(
            session.scripts_executed() >= 1,
            "the page script should execute in the content process"
        );
        assert_eq!(session.script_failures(), 0);
        let text = session.document_text(3).unwrap();
        assert!(
            text.contains("after"),
            "DOM text should show the script's result: {text}"
        );
        let pixels = session.handle(IpcMessage::Capture { window_id: 3 }).unwrap();
        assert!(matches!(pixels, IpcMessage::Pixels { window_id: 3, .. }));
    }

    #[test]
    fn input_events_round_trip_through_kind_and_detail() {
        use jawn_ui::{InputEvent, Key, Modifiers, PointerButton};
        let modifiers = Modifiers {
            shift: true,
            ctrl: false,
            alt: false,
            logo: false,
        };
        let events = vec![
            InputEvent::PointerMove { x: 12, y: -4 },
            InputEvent::PointerButton {
                x: 5,
                y: 6,
                button: PointerButton::Left,
                pressed: true,
            },
            InputEvent::PointerButton {
                x: 5,
                y: 6,
                button: PointerButton::Other(9),
                pressed: false,
            },
            InputEvent::PointerAxis {
                x: 10,
                y: 20,
                dx: -3,
                dy: 5,
            },
            InputEvent::Key {
                key: Key::Enter,
                pressed: true,
                modifiers: modifiers.clone(),
            },
            InputEvent::Key {
                key: Key::Character(','),
                pressed: true,
                modifiers: Modifiers {
                    shift: false,
                    ctrl: true,
                    alt: false,
                    logo: false,
                },
            },
            InputEvent::Text {
                text: "hi, there".to_string(),
            },
            InputEvent::Preedit {
                text: "に".to_string(),
            },
            InputEvent::Focus { focused: true },
        ];
        for event in events {
            let (kind, detail) = encode_input_event(&event).expect("supported event");
            let decoded = decode_input_event(&kind, &detail).expect("decodes");
            assert_eq!(decoded, event);
        }
        assert!(decode_input_event("bogus", "x").is_none());
    }

    #[cfg(feature = "jawnjs")]
    #[test]
    fn pump_runs_timers_and_reports_changes_in_the_session() {
        let site = SiteKey::new("https://example.test", "default");
        let runtime = crate::select_runtime(Some("jawnjs")).unwrap();
        let policy = crate::host_page_policy(false);
        let mut session = ContentProcessSession::with_runtime(site, Some(runtime), policy);
        session.handle(IpcMessage::Surface {
            window_id: 5,
            width: 32,
            height: 16,
            format: "rgb24".to_string(),
        });
        let html = "<body><div id=\"o\">start</div><script>setTimeout(function(){ document.getElementById('o').textContent = 'later'; }, 20);</script></body>";
        session.handle(IpcMessage::Navigate {
            window_id: 5,
            url: "https://example.test/page".to_string(),
            html: html.to_string(),
        });
        assert!(session.document_text(5).unwrap().contains("start"));
        let first_changed = match session.handle(IpcMessage::Pump { window_id: 5 }).unwrap() {
            IpcMessage::Pumped { changed, .. } => changed,
            other => panic!("expected pumped, got {other:?}"),
        };
        if !first_changed {
            std::thread::sleep(std::time::Duration::from_millis(60));
            let later_changed = match session.handle(IpcMessage::Pump { window_id: 5 }).unwrap() {
                IpcMessage::Pumped { changed, .. } => changed,
                other => panic!("expected pumped, got {other:?}"),
            };
            assert!(later_changed, "the timer should fire on a later pump");
        }
        assert!(session.document_text(5).unwrap().contains("later"));
        assert!(session.async_pumps() >= 1);
    }

    #[cfg(feature = "jawnjs")]
    #[test]
    fn input_events_reach_page_scripts_in_the_content_process() {
        use jawn_ui::{InputEvent, PointerButton};
        let site = SiteKey::new("https://example.test", "default");
        let runtime = crate::select_runtime(Some("jawnjs")).unwrap();
        let policy = crate::host_page_policy(false);
        let mut session = ContentProcessSession::with_runtime(site, Some(runtime), policy);
        session.handle(IpcMessage::Surface {
            window_id: 9,
            width: 80,
            height: 40,
            format: "rgb24".to_string(),
        });
        let html = "<body style=\"margin:0\"><div id=\"b\" style=\"width:80px;height:40px;background:#233\"></div><div id=\"o\">idle</div><script>document.getElementById('b').addEventListener('click', function(){ document.getElementById('o').textContent = 'clicked'; });</script></body>";
        session.handle(IpcMessage::Navigate {
            window_id: 9,
            url: "https://example.test/page".to_string(),
            html: html.to_string(),
        });
        let events = [
            InputEvent::PointerMove { x: 12, y: 12 },
            InputEvent::PointerButton {
                x: 12,
                y: 12,
                button: PointerButton::Left,
                pressed: true,
            },
            InputEvent::PointerButton {
                x: 12,
                y: 12,
                button: PointerButton::Left,
                pressed: false,
            },
        ];
        for event in events {
            let (kind, detail) = encode_input_event(&event).unwrap();
            session.handle(IpcMessage::Input {
                window_id: 9,
                kind,
                detail,
            });
        }
        let text = session.document_text(9).unwrap();
        assert!(text.contains("clicked"), "DOM text should show the click: {text}");
    }

    #[cfg(feature = "jawnjs")]
    #[test]
    fn preedit_and_commit_reach_the_focused_control_end_to_end() {
        use jawn_ui::{InputEvent, PointerButton};
        let site = SiteKey::new("https://example.test", "default");
        let runtime = crate::select_runtime(Some("jawnjs")).unwrap();
        let policy = crate::host_page_policy(false);
        let mut session = ContentProcessSession::with_runtime(site, Some(runtime), policy);
        session.handle(IpcMessage::Surface {
            window_id: 9,
            width: 120,
            height: 40,
            format: "rgb24".to_string(),
        });
        let html = "<body style=\"margin:0\"><input id=\"f\" style=\"width:80px;height:20px\"><div id=\"o\">idle</div><script>\
            var log = [];\
            var f = document.getElementById('f');\
            f.addEventListener('compositionstart', function(){ log.push('compositionstart'); });\
            f.addEventListener('compositionupdate', function(){ log.push('compositionupdate'); });\
            f.addEventListener('compositionend', function(){ log.push('compositionend'); });\
            f.addEventListener('input', function(){ log.push('input'); document.getElementById('o').textContent = log.join(',') + ' value=' + f.value; });\
            </script></body>";
        session.handle(IpcMessage::Navigate {
            window_id: 9,
            url: "https://example.test/page".to_string(),
            html: html.to_string(),
        });
        let events = [
            InputEvent::PointerButton {
                x: 10,
                y: 10,
                button: PointerButton::Left,
                pressed: true,
            },
            InputEvent::PointerButton {
                x: 10,
                y: 10,
                button: PointerButton::Left,
                pressed: false,
            },
            InputEvent::Preedit {
                text: "に".to_string(),
            },
            InputEvent::Text {
                text: "日本".to_string(),
            },
        ];
        for event in events {
            let (kind, detail) = encode_input_event(&event).unwrap();
            session.handle(IpcMessage::Input {
                window_id: 9,
                kind,
                detail,
            });
        }
        let text = session.document_text(9).unwrap();
        assert!(text.contains("compositionstart"), "compositionstart reached the focused input: {text}");
        assert!(text.contains("compositionupdate"), "compositionupdate reached the focused input: {text}");
        assert!(text.contains("compositionend"), "compositionend reached the focused input: {text}");
        assert!(text.contains("value=日本"), "the commit inserted into the focused input, not the body: {text}");
    }

    #[cfg(unix)]
    #[test]
    fn window_content_host_switches_process_on_cross_site_navigation() {
        let log_path = std::env::temp_dir().join(format!(
            "jawn-web-a6-site-switch-{}.log",
            std::process::id()
        ));
        let log_path_s = log_path.to_string_lossy().to_string();
        let _ = std::fs::remove_file(&log_path);
        let site_a = SiteKey::new("https://a.test", "default");
        let script = format!(
            r#"
site=; profile=
while [ $# -gt 0 ]; do
  case "$1" in
    --site) site=$2; shift 2 ;;
    --profile) profile=$2; shift 2 ;;
    *) shift ;;
  esac
done
printf '{{"type":"hello","version":1,"site":"%s","profile":"%s"}}\n' "$site" "$profile"
read ready
while read line; do
  case "$line" in
    *'"type":"surface"'*) printf '%s\n' '{{"type":"frame","windowId":1,"sequence":1}}' ;;
    *'"type":"navigate"'*)
      url=$(printf '%s' "$line" | sed -n 's/.*"url":"\([^"]*\)".*/\1/p')
      printf '%s|%s\n' "$site" "$url" >> '{log}'
      printf '%s\n' '{{"type":"frame","windowId":1,"sequence":2}}' ;;
    *'"type":"capture"'*)
      case "$site" in
        *b.test*) printf '%s\n' '{{"type":"pixels","windowId":1,"sequence":2,"width":1,"height":1,"format":"rgb24","data":"/wAA"}}' ;;
        *) printf '%s\n' '{{"type":"pixels","windowId":1,"sequence":2,"width":1,"height":1,"format":"rgb24","data":"////"}}' ;;
      esac ;;
    *'"type":"shutdown"'*) exit 0 ;;
  esac
done
"#,
            log = log_path_s
        );
        let launch = ProcessLaunch {
            program: "/bin/sh".to_string(),
            args: vec![
                "-c".to_string(),
                script,
                "sh".to_string(),
                "--site".to_string(),
                "https://a.test".to_string(),
                "--profile".to_string(),
                "default".to_string(),
            ],
            env: Vec::new(),
            working_directory: None,
            site: site_a.clone(),
            sandbox: SandboxProfile::untrusted(),
        };
        let mut host = WindowContentHost::open_with_launch(
            1,
            "https://a.test/page",
            "<p>a</p>",
            launch,
            1,
            1,
            100,
        )
        .unwrap();
        let first_process = host.process.expect("a content process");
        let first_pixels = host.capture().unwrap().unwrap();
        assert_eq!(first_pixels.2, vec![255, 255, 255]);

        let switched = host
            .navigate("https://b.test/other", "<p>b</p>", 200)
            .unwrap();
        assert!(switched.switched, "cross-site navigation switches process");
        assert_eq!(switched.site.origin, "https://b.test");
        assert!(switched.process != first_process, "a new content process");
        assert_eq!(switched.previous, Some(first_process));
        assert_eq!(host.process, Some(switched.process));
        assert_eq!(host.host.view_process(1), Some(switched.process));
        assert_eq!(host.site_switches, 1);
        assert!(
            host.last_pixels.is_none(),
            "no rendered frame crosses the origin boundary"
        );
        assert_eq!(
            host.host.crash_reports().len(),
            1,
            "the old site's process is released"
        );
        let second_pixels = host.capture().unwrap().unwrap();
        assert_eq!(
            second_pixels.2,
            vec![255, 0, 0],
            "the new guest renders the new site's frame, not the old one's pixels"
        );

        let same = host
            .navigate("https://b.test/again", "<p>b2</p>", 300)
            .unwrap();
        assert!(!same.switched, "same-site navigation stays in the process");
        assert_eq!(same.process, switched.process);
        assert_eq!(same.previous, None);
        assert_eq!(host.process, Some(switched.process));
        assert_eq!(host.site_switches, 1);
        assert_eq!(host.capture().unwrap().unwrap().2, vec![255, 0, 0]);

        let log = std::fs::read_to_string(&log_path).unwrap();
        assert!(
            log.contains("https://a.test|https://a.test/page"),
            "guest A navigated only its own page: {log}"
        );
        assert!(
            log.contains("https://b.test|https://b.test/other"),
            "a fresh guest B navigated the new site: {log}"
        );
        assert!(
            log.contains("https://b.test|https://b.test/again"),
            "guest B handled the same-site navigation: {log}"
        );
        assert!(
            !log.contains("https://a.test|https://b.test"),
            "no document for site B was ever sent to site A's process: {log}"
        );
        let _ = std::fs::remove_file(&log_path);
        host.shutdown();
    }

    #[test]
    fn content_process_session_answers_accessibility_walker_and_applies_actions() {
        let mut session =
            ContentProcessSession::new(SiteKey::new("https://example.test", "default"));
        let navigate = IpcMessage::Navigate {
            window_id: 1,
            url: "https://example.test/a11y".to_string(),
            html: "<html><body><main><button id=\"go\" aria-label=\"Go\">Go</button>\
                   <input id=\"name\" aria-label=\"Name\"></main></body></html>"
                .to_string(),
        };
        assert!(matches!(
            session.handle(navigate),
            Some(IpcMessage::Frame { .. })
        ));
        let reply = session
            .handle(IpcMessage::Accessibility { window_id: 1 })
            .expect("accessibility reply");
        let IpcMessage::AccessibilityTree { window_id, entries } = reply else {
            panic!("expected AccessibilityTree, got {reply:?}");
        };
        assert_eq!(window_id, 1);
        let walker = AtspiWalker::from_wire(&entries).expect("walker parses");
        assert!(!walker.is_empty(), "the walker has entries");
        let button = walker
            .entries()
            .iter()
            .find(|entry| entry.role == crate::accessibility::Role::Button)
            .expect("button entry");
        assert_eq!(button.name, "Go");
        let textbox = walker
            .entries()
            .iter()
            .find(|entry| entry.role == crate::accessibility::Role::TextBox)
            .expect("textbox entry");
        let textbox_handle = textbox.handle;
        let button_handle = button.handle;

        let focus = session.handle(IpcMessage::Action {
            window_id: 1,
            kind: "accessibility".to_string(),
            target: textbox_handle.to_string(),
            value: "focus".to_string(),
        });
        assert!(matches!(focus, Some(IpcMessage::Frame { .. })));
        let reply = session
            .handle(IpcMessage::Accessibility { window_id: 1 })
            .expect("accessibility reply after focus");
        let IpcMessage::AccessibilityTree { entries, .. } = reply else {
            panic!("expected AccessibilityTree, got {reply:?}");
        };
        let focused = AtspiWalker::from_wire(&entries).expect("walker parses after focus");
        let textbox = focused
            .entry(textbox_handle)
            .expect("textbox still in the walker");
        assert!(
            textbox.states.iter().any(|state| state == "focused"),
            "focus action applied to the live DOM: {:?}",
            textbox.states
        );

        let activate = session.handle(IpcMessage::Action {
            window_id: 1,
            kind: "accessibility".to_string(),
            target: button_handle.to_string(),
            value: "activate".to_string(),
        });
        assert!(matches!(activate, Some(IpcMessage::Frame { .. })));
    }

    #[test]
    fn window_content_host_relays_accessibility_walker_and_actions() {
        let site = SiteKey::new("https://example.test", "default");
        let script = r#"printf '%s\n' '{"type":"hello","version":1,"site":"https://example.test","profile":"default"}'
read ready
while read line; do
  case "$line" in
    *'"type":"surface"'*) printf '%s\n' '{"type":"frame","windowId":1,"sequence":1}' ;;
    *'"type":"navigate"'*) printf '%s\n' '{"type":"frame","windowId":1,"sequence":2}' ;;
    *'"type":"capture"'*) printf '%s\n' '{"type":"pixels","windowId":1,"sequence":2,"width":1,"height":1,"format":"rgb24","data":"////"}' ;;
    *'"type":"accessibility"'*) printf '%s\n' '{"type":"accessibilityTree","windowId":1,"entries":"1\t0\t\tdocument\t6d61696e\t\t\t0\t-"}' ;;
    *'"type":"action"'*) printf '%s\n' '{"type":"frame","windowId":1,"sequence":3}' ;;
    *'"type":"shutdown"'*) exit 0 ;;
  esac
done"#;
        let launch = ProcessLaunch {
            program: "/bin/sh".to_string(),
            args: vec!["-c".to_string(), script.to_string()],
            env: Vec::new(),
            working_directory: None,
            site: site.clone(),
            sandbox: SandboxProfile::untrusted(),
        };
        let mut host = WindowContentHost::open_with_launch(
            1,
            "https://example.test/page",
            "<p>a</p>",
            launch,
            1,
            1,
            100,
        )
        .unwrap();
        let walker = host
            .accessibility_walker()
            .unwrap()
            .expect("walker reply");
        assert_eq!(walker.entries().len(), 1);
        assert_eq!(walker.entries()[0].role, crate::accessibility::Role::Document);
        assert_eq!(walker.entries()[0].name, "main");
        assert!(
            host.send_accessibility_action(1, AccessibilityAction::Focus)
                .unwrap(),
            "the guest accepted the focus action"
        );
        assert!(
            host.send_accessibility_action(1, AccessibilityAction::Activate)
                .unwrap(),
            "the guest accepted the activate action"
        );
        host.shutdown();
    }
}

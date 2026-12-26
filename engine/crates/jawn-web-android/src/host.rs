//! The Android `SurfaceView` page host for `jawn-web` (A8).
//!
//! One `AndroidPageHost` owns one parsed page, its selected JS runtime, the
//! content-process binding for the page's site and the attached frame target
//! (an `AndroidSurface` on the device, a recording target in desktop tests).
//! Rendering is damage-driven: the host lays out and posts a frame only when
//! the page revision or viewport changed and the Activity is rendering, so an
//! idle page posts zero frames. Touch, IME, lifecycle and the JNI bridge slice
//! all enter through this one host.

use std::sync::{Arc, Mutex};

use jawn_ui::FrameBuffer;
use jawn_web::{
    select_runtime, JsError, JsRuntime, Page, PagePolicy, ProcessId, ProcessPolicy,
    ProcessTable, SandboxProfile, SiteKey,
};

use crate::{
    accessibility, AndroidBridge, AndroidImeEvent, BackController, BackOutcome, BridgeError,
    BridgeTransport, DisplayMetrics, DownloadBridge, DownloadReceipt, DownloadTransport,
    FileChooserBridge, FileChooserRequest, HostIoError, ImeBridge, ImeOutcome, LifecycleController,
    LifecycleEffects, LifecycleEvent, LifecycleState, NotificationBridge, NotificationTransport,
    TouchAdapter, TouchEvent, TouchOutcome, AndroidAccessibilityNode, AndroidPermissionAsk,
    AndroidPermissionBridge, AndroidPermissionResult,
};
use jawn_web::{PermissionDecision, PermissionError, PermissionPolicy};

/// Where a rendered page frame is presented (`ANativeWindow` on Android).
pub trait FrameTarget: Send {
    fn present(&mut self, frame: &FrameBuffer) -> Result<(), String>;
    /// Resize the target's buffer geometry; an existing SurfaceView keeps the
    /// same target across resizes.
    fn resize(&mut self, _width: u32, _height: u32) -> Result<(), String> {
        Ok(())
    }
}

/// A desktop test target that records the dimensions of every presented frame.
#[derive(Clone, Default)]
pub struct RecordingFrameTarget {
    frames: Arc<Mutex<Vec<(u32, u32)>>>,
}

impl RecordingFrameTarget {
    pub fn new() -> RecordingFrameTarget {
        RecordingFrameTarget::default()
    }

    pub fn frames(&self) -> Vec<(u32, u32)> {
        self.frames
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
            .clone()
    }

    pub fn count(&self) -> usize {
        self.frames
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
            .len()
    }
}

impl FrameTarget for RecordingFrameTarget {
    fn present(&mut self, frame: &FrameBuffer) -> Result<(), String> {
        self.frames
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
            .push((frame.width(), frame.height()));
        Ok(())
    }
}

/// The Android host for one page and one `SurfaceView`.
pub struct AndroidPageHost {
    page: Page,
    runtime: Box<dyn JsRuntime>,
    origin: String,
    first_party: bool,
    width: u32,
    height: u32,
    processes: ProcessTable,
    process_policy: ProcessPolicy,
    site: SiteKey,
    process: ProcessId,
    target: Option<Box<dyn FrameTarget>>,
    needs_frame: bool,
    last_revision: Option<u64>,
    frames_presented: u64,
    touch: TouchAdapter,
    ime: ImeBridge,
    lifecycle: LifecycleController,
    bridge: AndroidBridge,
    notifications: NotificationBridge,
    chooser: FileChooserBridge,
    downloads: DownloadBridge,
    permissions: AndroidPermissionBridge,
    back: BackController,
    display: DisplayMetrics,
    last_error: Option<String>,
}

/// Maximum script-failure detail carried in `last_error`, so the Android log
/// stays bounded while still naming the first fault.
const FAILURE_SAMPLE_CHARS: usize = 160;

/// Summarize a page's contained script failures (None when the page ran clean).
fn script_failure_summary(report: &jawn_web::ScriptReport) -> Option<String> {
    let first = report.failures.first()?;
    let mut sample = first.summary();
    if sample.chars().count() > FAILURE_SAMPLE_CHARS {
        sample = sample.chars().take(FAILURE_SAMPLE_CHARS).collect::<String>();
        sample.push_str("...");
    }
    Some(format!(
        "{} script failure(s): {sample}",
        report.failures.len()
    ))
}

/// The C ABI outcome for a page load: 1 with the failure summary (or an empty
/// error) on success, 0 with the error message on a hard failure.
pub fn load_result_abi(result: Result<(), String>, summary: Option<&str>) -> (i32, String) {
    match result {
        Ok(()) => (1, summary.unwrap_or("").to_string()),
        Err(error) => (0, error),
    }
}

impl AndroidPageHost {
    /// Create a host for `html` at `origin` in a new content process bound to
    /// the site. `first_party` selects the Manager policy (and installs the
    /// `jawnos.android` bridge); untrusted content gets the house web policy.
    pub fn new(
        html: &str,
        origin: &str,
        width: u32,
        height: u32,
        first_party: bool,
    ) -> Result<AndroidPageHost, String> {
        let width = width.max(1);
        let height = height.max(1);
        let mut process_policy = ProcessPolicy::default();
        process_policy.sandbox = if first_party {
            SandboxProfile::first_party()
        } else {
            SandboxProfile::untrusted()
        };
        let mut processes = ProcessTable::new();
        let site = SiteKey::new(origin, "android");
        let process = processes
            .acquire(site.clone(), &process_policy)
            .map_err(|error| error.to_string())?;
        let policy = if first_party {
            PagePolicy::first_party()
        } else {
            PagePolicy::untrusted()
        };
        let mut page = Page::parse(html);
        page.set_viewport(width as i32, height as i32);
        let mut runtime = select_runtime(Some("jawnjs")).map_err(|error| error.to_string())?;
        let mut last_error = match page.run_page(origin, &mut *runtime, &policy, crate::now_ms()) {
            Ok(report) => script_failure_summary(&report),
            Err(error) => Some(error.to_string()),
        };
        // `run_page` installs the script/session host functions; the page
        // history and clipboard shims are added here so the Android Back
        // button and copy/paste see the page's own entries.
        if let Err(error) = page.install_history_host_functions(origin, &mut *runtime) {
            last_error = Some(error.to_string());
        }
        if let Err(error) = page.install_clipboard_host_functions(&mut *runtime) {
            last_error = Some(error.to_string());
        }
        let bridge = AndroidBridge::new(first_party);
        if first_party {
            if let Err(error) = bridge.install(&mut *runtime) {
                last_error = Some(error.to_string());
            }
        }
        let notifications = NotificationBridge::new(first_party);
        if let Err(error) = notifications.install(&mut *runtime) {
            last_error = Some(error.to_string());
        }
        let permission_policy = if first_party {
            PermissionPolicy::first_party()
        } else {
            PermissionPolicy::house_untrusted()
        };
        let permissions = AndroidPermissionBridge::new(
            origin,
            permission_policy,
            page.permissions.clone(),
        );
        let display = DisplayMetrics::new(width as i32, height as i32, 1.0);
        let mut lifecycle = LifecycleController::new(false);
        lifecycle.handle(LifecycleEvent::Resume);
        let host = AndroidPageHost {
            page,
            runtime,
            origin: origin.to_string(),
            first_party,
            width,
            height,
            processes,
            process_policy,
            site,
            process,
            target: None,
            needs_frame: true,
            last_revision: None,
            frames_presented: 0,
            touch: TouchAdapter::new(),
            ime: ImeBridge::new(),
            lifecycle,
            bridge,
            notifications,
            chooser: FileChooserBridge::new(),
            downloads: DownloadBridge::new(),
            permissions,
            back: BackController::new(),
            display,
            last_error,
        };
        host.page.set_visible(true);
        Ok(host)
    }

    pub fn origin(&self) -> &str {
        &self.origin
    }

    pub fn first_party(&self) -> bool {
        self.first_party
    }

    pub fn site_key(&self) -> &SiteKey {
        &self.site
    }

    pub fn process_id(&self) -> ProcessId {
        self.process
    }

    pub fn width(&self) -> u32 {
        self.width
    }

    pub fn height(&self) -> u32 {
        self.height
    }

    pub fn frames_presented(&self) -> u64 {
        self.frames_presented
    }

    pub fn last_error(&self) -> Option<&str> {
        self.last_error.as_deref()
    }

    pub fn page(&self) -> &Page {
        &self.page
    }

    pub fn page_mut(&mut self) -> &mut Page {
        &mut self.page
    }

    pub fn runtime_mut(&mut self) -> &mut dyn JsRuntime {
        &mut *self.runtime
    }

    pub fn lifecycle_state(&self) -> LifecycleState {
        self.lifecycle.state()
    }

    pub fn audio_running(&self) -> bool {
        self.lifecycle.effects().audio_running
    }

    pub fn bridge(&self) -> AndroidBridge {
        self.bridge.clone()
    }

    /// Install the transport a `jawnos.android.call` crosses.
    pub fn set_bridge_transport<T: BridgeTransport + 'static>(&self, transport: T) {
        self.bridge.set_transport(transport);
    }

    pub fn invoke_bridge(
        &self,
        capability: &str,
        method: &str,
        args: &[String],
    ) -> Result<String, BridgeError> {
        self.bridge.invoke(capability, method, args)
    }

    /// Attach the SurfaceView frame target; the first present posts a frame.
    pub fn attach(
        &mut self,
        mut target: Box<dyn FrameTarget>,
        width: u32,
        height: u32,
    ) -> Result<(), String> {
        if width > 0 && height > 0 {
            self.width = width;
            self.height = height;
            self.page.set_viewport(width as i32, height as i32);
            target.resize(width, height)?;
        }
        self.target = Some(target);
        self.needs_frame = true;
        Ok(())
    }

    /// The SurfaceView went away; keep the page alive for a later reattach.
    pub fn detach(&mut self) {
        self.target = None;
        self.needs_frame = true;
    }

    pub fn is_attached(&self) -> bool {
        self.target.is_some()
    }

    /// Resize the viewport and the target's buffer geometry.
    pub fn resize(&mut self, width: u32, height: u32) -> Result<(), String> {
        let width = width.max(1);
        let height = height.max(1);
        if width == self.width && height == self.height {
            return Ok(());
        }
        self.width = width;
        self.height = height;
        self.page.set_viewport(width as i32, height as i32);
        if let Some(target) = self.target.as_mut() {
            target.resize(width, height)?;
        }
        self.needs_frame = true;
        Ok(())
    }

    /// Replace the page (a new URL/HTML from the app). The content process is
    /// rebound to the new site, the runtime is rebuilt and the bridge keeps
    /// its transport.
    pub fn load_html(
        &mut self,
        html: &str,
        origin: &str,
        first_party: bool,
    ) -> Result<(), String> {
        self.processes.release(self.process);
        self.site = SiteKey::new(origin, "android");
        self.process_policy.sandbox = if first_party {
            SandboxProfile::first_party()
        } else {
            SandboxProfile::untrusted()
        };
        self.process = self
            .processes
            .acquire(self.site.clone(), &self.process_policy)
            .map_err(|error| error.to_string())?;
        let policy = if first_party {
            PagePolicy::first_party()
        } else {
            PagePolicy::untrusted()
        };
        let mut page = Page::parse(html);
        page.set_viewport(self.width as i32, self.height as i32);
        let mut runtime = select_runtime(Some("jawnjs")).map_err(|error| error.to_string())?;
        self.origin = origin.to_string();
        self.first_party = first_party;
        self.bridge.set_first_party(first_party);
        self.notifications.set_first_party(first_party);
        self.permissions.set_origin(origin);
        self.permissions.set_policy(if first_party {
            PermissionPolicy::first_party()
        } else {
            PermissionPolicy::house_untrusted()
        });
        self.last_error = None;
        match page.run_page(origin, &mut *runtime, &policy, crate::now_ms()) {
            Ok(report) => self.last_error = script_failure_summary(&report),
            Err(error) => self.last_error = Some(error.to_string()),
        }
        if let Err(error) = page.install_history_host_functions(origin, &mut *runtime) {
            self.last_error = Some(error.to_string());
        }
        if let Err(error) = page.install_clipboard_host_functions(&mut *runtime) {
            self.last_error = Some(error.to_string());
        }
        if first_party {
            if let Err(error) = self.bridge.install(&mut *runtime) {
                self.last_error = Some(error.to_string());
            }
        }
        if let Err(error) = self.notifications.install(&mut *runtime) {
            self.last_error = Some(error.to_string());
        }
        self.page = page;
        self.runtime = runtime;
        self.page.set_visible(self.lifecycle.effects().visible);
        self.last_revision = None;
        self.needs_frame = true;
        Ok(())
    }

    /// Render and post one frame when the page changed and the Activity is
    /// foreground; returns `true` when a frame was presented.
    pub fn present_if_needed(&mut self) -> Result<bool, String> {
        if !self.lifecycle.effects().render_frames {
            return Ok(false);
        }
        let revision = self.page.revision();
        if !self.needs_frame && self.last_revision == Some(revision) {
            return Ok(false);
        }
        let Some(target) = self.target.as_mut() else {
            return Err("no Android SurfaceView attached".to_string());
        };
        let frame = self.page.frame(self.width as i32, self.height as i32);
        target.present(&frame)?;
        self.last_revision = Some(revision);
        self.needs_frame = false;
        self.frames_presented += 1;
        Ok(true)
    }

    /// Drive one host-loop turn: queued XHR/WebSocket work, due timers/animation
    /// frames and promise jobs. Returns the number of async events delivered.
    pub fn pump_async_at(&mut self, now_ms: u64) -> Result<usize, String> {
        let events = self
            .page
            .pump_async_at(&mut *self.runtime, 1024, now_ms)
            .map_err(|error: JsError| error.to_string())?;
        if events > 0 {
            self.needs_frame = true;
        }
        Ok(events)
    }

    /// The next timer/rAF deadline the host loop must wake for, or `None` when
    /// the page is idle or hidden (zero timed frames).
    pub fn next_wakeup_ms(&self) -> Option<u64> {
        if self.lifecycle.effects().allows_timers() {
            self.page.next_wakeup_ms()
        } else {
            None
        }
    }

    /// Apply one Activity lifecycle callback: timers/rendering follow the
    /// visible state and playing media pauses unless background audio is on.
    pub fn lifecycle(&mut self, event: LifecycleEvent) -> LifecycleEffects {
        let effects = self.lifecycle.handle(event);
        self.page.set_visible(effects.visible);
        if !effects.audio_running {
            self.page.media.pause_all_playing();
        }
        if effects.visible {
            self.needs_frame = true;
        }
        effects
    }

    /// Feed one Android touch sample into the page.
    pub fn touch(&mut self, touch: TouchEvent) -> TouchOutcome {
        if !self.lifecycle.effects().visible {
            return TouchOutcome::default();
        }
        self.touch
            .handle(&mut self.page, &mut *self.runtime, touch)
    }

    /// Feed one Android IME or key event into the focused control.
    pub fn ime(&mut self, event: AndroidImeEvent) -> ImeOutcome {
        if !self.lifecycle.effects().visible {
            return ImeOutcome::default();
        }
        let outcome = self.ime.handle(&mut self.page, &mut *self.runtime, event);
        if outcome.editable {
            self.back.set_keyboard_visible(true);
        }
        outcome
    }

    /// The notification bridge (`Notification`/`jawnosNotifications`).
    pub fn notifications(&self) -> NotificationBridge {
        self.notifications.clone()
    }

    /// Install the transport a posted notice crosses.
    pub fn set_notification_transport<T: NotificationTransport + 'static>(&self, transport: T) {
        self.notifications.set_transport(transport);
    }

    /// Install the transport a delivered download crosses.
    pub fn set_download_transport<T: DownloadTransport + 'static>(&mut self, transport: T) {
        self.downloads.set_transport(transport);
    }

    /// Ask the engine's permission broker for `permission`, returning the
    /// engine decision and (when it queued a prompt) the Android ask.
    pub fn request_permission(
        &self,
        permission: jawn_web::Permission,
        user_gesture: bool,
    ) -> (PermissionDecision, Option<AndroidPermissionAsk>) {
        self.permissions
            .request(permission, user_gesture, crate::now_ms())
    }

    /// Apply the Java shell's `onRequestPermissionsResult`.
    pub fn on_permission_result(
        &self,
        request_code: i32,
        results: &[bool],
    ) -> Result<Option<AndroidPermissionResult>, PermissionError> {
        self.permissions
            .on_permission_result(request_code, results, crate::now_ms())
    }

    pub fn permission_prompts(&self) -> Vec<AndroidPermissionAsk> {
        self.permissions.pending_asks()
    }

    pub fn answer_permission(
        &self,
        prompt_id: u64,
        decision: PermissionDecision,
    ) -> Result<(String, jawn_web::Permission), PermissionError> {
        self.permissions.answer(prompt_id, decision, crate::now_ms())
    }

    /// Open the file chooser for a `<input type=file>` tap.
    pub fn open_file_chooser(
        &mut self,
        node: jawn_web::NodeId,
    ) -> Result<FileChooserRequest, HostIoError> {
        if !self.lifecycle.effects().visible {
            return Err(HostIoError::NotFileInput);
        }
        self.chooser.request(&self.page, node)
    }

    /// Apply the file chooser's activity result.
    pub fn file_chooser_result(&mut self, names: &[&str]) -> Result<bool, HostIoError> {
        let chooser = std::mem::take(&mut self.chooser);
        let mut chooser = chooser;
        let outcome = chooser.apply(&mut self.page, &mut *self.runtime, names);
        self.chooser = chooser;
        if outcome == Ok(true) {
            self.needs_frame = true;
        }
        outcome
    }

    /// The person cancelled the file picker.
    pub fn cancel_file_chooser(&mut self) -> Result<(), HostIoError> {
        self.chooser.cancel()
    }

    pub fn file_chooser_open(&self) -> bool {
        self.chooser.is_open()
    }

    /// Offer a response to the download bridge (an attachment delivery).
    pub fn offer_download(
        &mut self,
        url: &str,
        response: &jawn_web::HttpResponse,
    ) -> Result<DownloadReceipt, HostIoError> {
        self.downloads.offer(&self.page, url, response)
    }

    /// Apply the Android `onConfigurationChanged`/`onApplyWindowInsets` display
    /// facts: the viewport follows density and the page repaints.
    pub fn set_display_metrics(&mut self, metrics: DisplayMetrics) {
        self.display = metrics;
        let (width, height) = self.display.viewport_css();
        let _ = self.resize(width as u32, height as u32);
        self.needs_frame = true;
    }

    pub fn display_metrics(&self) -> DisplayMetrics {
        self.display
    }

    /// Apply one Android hardware Back press.
    pub fn back(&mut self, keyboard_shown: bool) -> BackOutcome {
        if !self.lifecycle.effects().visible {
            return BackOutcome::Exit;
        }
        let outcome = self
            .back
            .back(&mut self.page, &mut *self.runtime, keyboard_shown);
        match outcome {
            BackOutcome::PageConsumed | BackOutcome::HistoryBack { .. } => {
                self.needs_frame = true;
            }
            BackOutcome::HiddenKeyboard => {}
            BackOutcome::Exit => {}
        }
        outcome
    }

    /// The soft keyboard visibility the host last recorded.
    pub fn keyboard_visible(&self) -> bool {
        self.back.keyboard_visible()
    }

    /// The Android accessibility tree for the current page.
    pub fn accessibility_snapshot(&self) -> Vec<AndroidAccessibilityNode> {
        accessibility::snapshot(&self.page)
    }

    /// Perform one Android accessibility action by bridge node id.
    pub fn accessibility_action(
        &mut self,
        accessibility_id: i32,
        action: i32,
        text: Option<&str>,
        scroll_delta: Option<i32>,
    ) -> Result<accessibility::AccessibilityActionOutcome, accessibility::AccessibilityActionError>
    {
        let outcome = accessibility::perform_action(
            &mut self.page,
            &mut *self.runtime,
            accessibility_id,
            action,
            text,
            scroll_delta,
        )?;
        if outcome.handled {
            self.needs_frame = true;
        }
        Ok(outcome)
    }
}


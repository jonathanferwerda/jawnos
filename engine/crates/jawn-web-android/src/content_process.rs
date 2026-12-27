//! Android multiprocess content-process host for `jawn-web` pages (A8.2).
//!
//! A8.1 runs the page inside the app process (`AndroidPageHost`). This module
//! is the A8.2 seam: the page runs in a separate content process launched
//! from a `ProcessLaunch` (`jawn-web --content-process --ipc-stdio ...`, or an
//! in-app isolated process speaking the same IPC channel). The guest renders
//! the page at the window's surface size and ships RGB24 pixels; the host
//! converts them into a `FrameBuffer` and posts it through the app's
//! `FrameTarget` (the Android `SurfaceView` on device, a recording target on
//! the desktop tests).
//!
//! The same `WindowContentHost` the desktop host drives owns the process:
//! `ProcessHost` binds the sandbox profile (`SandboxProfile::first_party()`
//! for a trusted Manager origin, `untrusted()` otherwise), the supervisor
//! relaunches a crashed guest after its backoff and the window is re-navigated
//! to its page on restart.

use jawn_ui::{Color, FrameBuffer};
use jawn_web::{
    ContentHostStep, ProcessError, ProcessId, ProcessLaunch, ProcessSpec, PumpStatus,
    SandboxProfile, SiteKey, WindowContentHost,
};

use crate::FrameTarget;

/// The profile the Android host routes every page window through.
pub const ANDROID_PROFILE: &str = "android";

/// The JS runtime a content process on the phone speaks (jawnjs).
pub const ANDROID_CONTENT_RUNTIME: &str = "jawnjs";

/// Build the content-process launch for an Android page at `origin`.
///
/// `first_party` selects the Manager sandbox (`SandboxProfile::first_party()`)
/// so the route bridge and first-party capabilities never reach untrusted
/// content; anything else gets the house untrusted sandbox with its resource
/// limits and no-new-privs isolation. The environment is the house minimum
/// (`JAWNOS_SITE`, `JAWNOS_PROFILE`, `JAWNOS_SANDBOX`), never the app's.
pub fn android_content_launch(
    program: impl Into<String>,
    origin: &str,
    first_party: bool,
) -> ProcessLaunch {
    let site = SiteKey::new(origin, ANDROID_PROFILE);
    let sandbox = if first_party {
        SandboxProfile::first_party()
    } else {
        SandboxProfile::untrusted()
    };
    let spec = ProcessSpec {
        id: ProcessId(1),
        site,
        sandbox,
    };
    let mut launch = ProcessLaunch::for_content_process(program, &spec);
    // The spec builder does not emit the JS runtime flag; the Android guest
    // always selects the own jawnjs runtime.
    launch.args.push("--runtime".to_string());
    launch.args.push(ANDROID_CONTENT_RUNTIME.to_string());
    launch
}

/// Build the content-process launch for the page at `url`: the URL's origin
/// (http/https) keys the sandbox and the IPC handshake, so an invalid URL is
/// refused instead of defaulting to an untrusted blank site.
pub fn android_content_launch_for_url(
    program: impl Into<String>,
    url: &str,
    first_party: bool,
) -> Result<ProcessLaunch, String> {
    let site = SiteKey::from_url(url, ANDROID_PROFILE)
        .ok_or_else(|| format!("content load needs an http(s) page url, got {url:?}"))?;
    Ok(android_content_launch(program, &site.origin, first_party))
}

/// Convert a captured RGB24 frame from a content process into a `FrameBuffer`.
///
/// The guest ships 3 bytes per pixel in row-major order (`snapshot_page`); the
/// Android SurfaceView target expects opaque RGBA pixels.
pub fn rgb24_frame(width: u32, height: u32, rgb: &[u8]) -> Result<FrameBuffer, String> {
    let expected = width as usize * height as usize * 3;
    if width == 0 || height == 0 || rgb.len() != expected {
        return Err(format!(
            "rgb24 frame is {} bytes, expected {expected} for {width}x{height}",
            rgb.len()
        ));
    }
    let mut pixels = Vec::with_capacity(width as usize * height as usize);
    for chunk in rgb.chunks_exact(3) {
        pixels.push(Color::rgba(chunk[0], chunk[1], chunk[2], 255));
    }
    let mut frame = FrameBuffer::new(width, height);
    if !frame.copy_pixels(&pixels) {
        return Err("rgb24 frame size does not match the buffer".to_string());
    }
    Ok(frame)
}

/// One Android page window hosted in a separate content process, with its
/// rendered frames bound into the app's `SurfaceView` target.
pub struct AndroidContentHost {
    window: WindowContentHost,
    target: Option<Box<dyn FrameTarget>>,
    width: u32,
    height: u32,
    frames_presented: u64,
    last_frame: Option<(u32, u32)>,
}

impl AndroidContentHost {
    /// Open `url`/`html` in a new sandboxed content process launched from
    /// `program` and route window `window_id` to it.
    #[allow(clippy::too_many_arguments)]
    pub fn open(
        window_id: u64,
        url: &str,
        html: &str,
        program: impl Into<String>,
        runtime: Option<&str>,
        width: u32,
        height: u32,
        now_ms: u64,
    ) -> Result<AndroidContentHost, ProcessError> {
        let width = width.max(1);
        let height = height.max(1);
        let window = WindowContentHost::open(
            window_id,
            url,
            html,
            program,
            runtime,
            width,
            height,
            now_ms,
        )?;
        Ok(AndroidContentHost::from_window(window, width, height))
    }

    /// Open a window from a caller-built launch: `android_content_launch` for
    /// an Android guest, or a test guest script.
    #[allow(clippy::too_many_arguments)]
    pub fn open_with_launch(
        window_id: u64,
        url: &str,
        html: &str,
        launch: ProcessLaunch,
        width: u32,
        height: u32,
        now_ms: u64,
    ) -> Result<AndroidContentHost, ProcessError> {
        let width = width.max(1);
        let height = height.max(1);
        let window =
            WindowContentHost::open_with_launch(window_id, url, html, launch, width, height, now_ms)?;
        Ok(AndroidContentHost::from_window(window, width, height))
    }

    fn from_window(window: WindowContentHost, width: u32, height: u32) -> AndroidContentHost {
        AndroidContentHost {
            window,
            target: None,
            width,
            height,
            frames_presented: 0,
            last_frame: None,
        }
    }

    pub fn window_id(&self) -> u64 {
        self.window.window_id
    }

    pub fn width(&self) -> u32 {
        self.width
    }

    pub fn height(&self) -> u32 {
        self.height
    }

    /// The content process currently routing the window.
    pub fn process_id(&self) -> Option<ProcessId> {
        self.window.process
    }

    pub fn frames_presented(&self) -> u64 {
        self.frames_presented
    }

    /// Dimensions of the last frame posted to the SurfaceView.
    pub fn last_frame(&self) -> Option<(u32, u32)> {
        self.last_frame
    }

    /// How many times a crashed guest was relaunched and re-navigated.
    pub fn restarts(&self) -> u64 {
        self.window.restarts
    }

    pub fn last_crash(&self) -> Option<&str> {
        self.window.last_crash.as_deref()
    }

    /// Bind the app's SurfaceView target; `present` posts the guest's frames
    /// there. A size change reconfigures the guest's window surface first.
    pub fn attach(
        &mut self,
        mut target: Box<dyn FrameTarget>,
        width: u32,
        height: u32,
    ) -> Result<(), String> {
        let width = width.max(1);
        let height = height.max(1);
        if width != self.width || height != self.height {
            self.window
                .resize(width, height)
                .map_err(|error| error.to_string())?;
            self.width = width;
            self.height = height;
        }
        target
            .resize(width, height)
            .map_err(|error| error.to_string())?;
        self.target = Some(target);
        Ok(())
    }

    /// The SurfaceView went away; the guest keeps running for a later attach.
    pub fn detach(&mut self) {
        self.target = None;
    }

    /// Take the attached SurfaceView target back so a reloaded page can bind
    /// the same `ANativeWindow` to its new guest.
    pub fn take_target(&mut self) -> Option<Box<dyn FrameTarget>> {
        self.target.take()
    }

    pub fn is_attached(&self) -> bool {
        self.target.is_some()
    }

    /// Capture the guest's current frame and post it to the attached target;
    /// returns `true` when a frame was presented.
    pub fn present(&mut self) -> Result<bool, ProcessError> {
        let Some(target) = self.target.as_mut() else {
            return Err(ProcessError::LaunchFailed(
                "no Android SurfaceView attached".to_string(),
            ));
        };
        let Some((width, height, rgb)) = self.window.capture()? else {
            return Ok(false);
        };
        let frame = rgb24_frame(width, height, &rgb).map_err(ProcessError::LaunchFailed)?;
        target
            .present(&frame)
            .map_err(ProcessError::LaunchFailed)?;
        self.frames_presented += 1;
        self.last_frame = Some((width, height));
        Ok(true)
    }

    /// Resize the viewport and the SurfaceView's buffer geometry.
    pub fn resize(&mut self, width: u32, height: u32) -> Result<(), ProcessError> {
        let width = width.max(1);
        let height = height.max(1);
        if width == self.width && height == self.height {
            return Ok(());
        }
        self.window.resize(width, height)?;
        self.width = width;
        self.height = height;
        if let Some(target) = self.target.as_mut() {
            target
                .resize(width, height)
                .map_err(ProcessError::LaunchFailed)?;
        }
        Ok(())
    }

    /// Forward a typed input event (pointer/key/text/focus) to the guest.
    pub fn input(&mut self, event: &jawn_ui::InputEvent) -> Result<(), ProcessError> {
        self.window.send_input_event(event)
    }

    /// Forward the raw `(kind, detail)` input pair to the guest.
    pub fn input_kind(&mut self, kind: &str, detail: &str) -> Result<(), ProcessError> {
        self.window.send_input(kind, detail)
    }

    /// Ask the guest to run due timers/async work.
    pub fn pump(&mut self) -> Result<PumpStatus, ProcessError> {
        self.window.pump()
    }

    /// Poll child health: detect a crash (recorded by the supervisor) and,
    /// once the backoff cooldown elapses, relaunch and re-navigate the window.
    pub fn step(&mut self, now_ms: u64) -> Result<ContentHostStep, ProcessError> {
        self.window.step(now_ms)
    }

    /// Ask the child to shut down and release the window's view.
    pub fn shutdown(&mut self) {
        self.window.shutdown();
    }
}

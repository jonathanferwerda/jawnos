//! Optional Wayland surface adapter and runnable host for the retained scene.
//!
//! This is the client-side bridge to `jawnos-compositor` (or any Wayland
//! compositor): it binds `wl_compositor`, `wl_shm` and `xdg_wm_base`, creates
//! one toplevel and presents the CPU target as a `wl_shm` buffer. The
//! compositor stays C/wlroots; this module never links wlroots.
//!
//! `WaylandWindow` is the surface; `WaylandHost` drives it: it sizes the host
//! from configure events, waits for buffer release, presents only changed
//! damage and blocks in the event queue when idle (zero idle frames). It is
//! behind the `wayland` feature.

use std::collections::VecDeque;
use std::fs::File;
use std::io::{Seek, SeekFrom, Write};
use std::os::fd::{AsFd, AsRawFd, FromRawFd, RawFd};
use std::time::{Duration, Instant};

use wayland_client::{
    delegate_noop,
    protocol::{
        wl_buffer, wl_compositor, wl_keyboard, wl_pointer, wl_registry, wl_seat, wl_shm,
        wl_shm_pool, wl_surface, wl_touch,
    },
    Connection, Dispatch, EventQueue, QueueHandle, WEnum,
};
use wayland_protocols::wp::text_input::zv3::client::{
    zwp_text_input_manager_v3, zwp_text_input_v3,
};
use wayland_protocols::xdg::shell::client::{xdg_surface, xdg_toplevel, xdg_wm_base};

use crate::cursor::Cursor;
use crate::geometry::Rect;
use crate::host::Host;
use crate::input::{
    key_from_evdev, InputEvent, Modifiers, PointerButton, TouchPhase,
};
use crate::pixel::FrameBuffer;
use crate::protocol::UiAction;
use crate::wayland_buffer::ShmBuffer;

/// The xdg app_id prefix the compositor binds to a reported page-window row.
pub const PAGE_SURFACE_PREFIX: &str = "jawnos-window:";

/// Normalise a page window id into the app_id of its content surface.
pub fn page_surface_app_id(window_id: &str) -> String {
    let token = window_id
        .split_whitespace()
        .collect::<Vec<_>>()
        .join("_");
    if token.is_empty() {
        return String::new();
    }
    format!("{}{}", PAGE_SURFACE_PREFIX, token)
}

/// One `wl_shm` toplevel owned by the engine.
pub struct WaylandWindow {
    event_queue: EventQueue<State>,
    state: State,
}

struct State {
    title: String,
    app_id: Option<String>,
    width: u32,
    height: u32,
    running: bool,
    configured: bool,
    size_changed: bool,
    compositor: Option<wl_compositor::WlCompositor>,
    shm: Option<wl_shm::WlShm>,
    wm_base: Option<xdg_wm_base::XdgWmBase>,
    surface: Option<wl_surface::WlSurface>,
    xdg: Option<(xdg_surface::XdgSurface, xdg_toplevel::XdgToplevel)>,
    buffer: Option<wl_buffer::WlBuffer>,
    pool: Option<wl_shm_pool::WlShmPool>,
    file: Option<File>,
    buffer_size: (u32, u32),
    in_flight: bool,
    seat: Option<wl_seat::WlSeat>,
    pointer: Option<wl_pointer::WlPointer>,
    pointer_serial: u32,
    cursor: Cursor,
    cursor_applied: Option<Cursor>,
    cursor_surface: Option<wl_surface::WlSurface>,
    cursor_buffer: Option<wl_buffer::WlBuffer>,
    cursor_pool: Option<wl_shm_pool::WlShmPool>,
    cursor_file: Option<File>,
    keyboard: Option<wl_keyboard::WlKeyboard>,
    touch: Option<wl_touch::WlTouch>,
    text_input_manager: Option<zwp_text_input_manager_v3::ZwpTextInputManagerV3>,
    text_input: Option<zwp_text_input_v3::ZwpTextInputV3>,
    ime_active: bool,
    ime_preedit: String,
    ime_commit: String,
    modifiers: Modifiers,
    pointer_pos: (i32, i32),
    input_events: VecDeque<InputEvent>,
}

impl State {
    fn new(title: &str, width: u32, height: u32) -> State {
        State {
            title: title.to_string(),
            app_id: None,
            width,
            height,
            running: true,
            configured: false,
            size_changed: false,
            compositor: None,
            shm: None,
            wm_base: None,
            surface: None,
            xdg: None,
            buffer: None,
            pool: None,
            file: None,
            buffer_size: (0, 0),
            in_flight: false,
            seat: None,
            pointer: None,
            pointer_serial: 0,
            cursor: Cursor::Auto,
            cursor_applied: None,
            cursor_surface: None,
            cursor_buffer: None,
            cursor_pool: None,
            cursor_file: None,
            keyboard: None,
            touch: None,
            text_input_manager: None,
            text_input: None,
            ime_active: false,
            ime_preedit: String::new(),
            ime_commit: String::new(),
            modifiers: Modifiers::default(),
            pointer_pos: (0, 0),
            input_events: VecDeque::new(),
        }
    }

    fn with_app_id(mut self, app_id: &str) -> State {
        self.app_id = if app_id.is_empty() {
            None
        } else {
            Some(app_id.to_string())
        };
        self
    }

    /// Apply an xdg_toplevel configure size; zero means keep our choice.
    fn apply_configure(&mut self, width: i32, height: i32) {
        if width <= 0 || height <= 0 {
            return;
        }
        let width = width as u32;
        let height = height as u32;
        if width != self.width || height != self.height {
            self.width = width;
            self.height = height;
            self.size_changed = true;
        }
    }

    /// Whether a present at this frame size needs a new wl_shm buffer/pool
    /// (none yet, or the window resized).
    fn needs_buffer_alloc(&self, width: u32, height: u32) -> bool {
        self.buffer_size != (width, height)
    }

    fn release_buffer(&mut self) {
        // Keep the buffer and its pool mapped until the next present replaces
        // them: the JawnOS compositor can still read the surface buffer after
        // wl_buffer.release, and destroying it there left the window blank.
        self.in_flight = false;
    }

    fn ensure_text_input(&mut self, qh: &QueueHandle<State>) {
        if self.text_input.is_some() {
            return;
        }
        let (Some(manager), Some(seat)) = (
            self.text_input_manager.clone(),
            self.seat.clone(),
        ) else {
            return;
        };
        let text_input = manager.get_text_input(&seat, qh, ());
        if self.ime_active {
            text_input.enable();
            text_input.set_content_type(
                zwp_text_input_v3::ContentHint::None,
                zwp_text_input_v3::ContentPurpose::Normal,
            );
            text_input.commit();
        }
        self.text_input = Some(text_input);
    }

    fn set_ime_active(&mut self, active: bool) -> bool {
        if active == self.ime_active {
            return false;
        }
        self.ime_active = active;
        if let Some(text_input) = self.text_input.as_ref() {
            if active {
                text_input.enable();
                text_input.set_content_type(
                    zwp_text_input_v3::ContentHint::None,
                    zwp_text_input_v3::ContentPurpose::Normal,
                );
            } else {
                text_input.disable();
                self.ime_preedit.clear();
                self.ime_commit.clear();
            }
            text_input.commit();
        }
        true
    }

    /// Show the CSS cursor picture as a `wl_shm` cursor surface. The pointer
    /// enter serial is what the protocol requires; before the first enter (or
    /// after a leave) the chosen cursor is kept and applied on enter.
    fn set_cursor(&mut self, cursor: Cursor, qh: &QueueHandle<State>) {
        self.cursor = cursor;
        self.cursor_applied = None;
        self.apply_cursor(qh);
    }

    fn apply_cursor(&mut self, qh: &QueueHandle<State>) {
        if self.pointer_serial == 0 || self.cursor_applied == Some(self.cursor) {
            return;
        }
        let (Some(pointer), Some(compositor), Some(shm)) = (
            self.pointer.clone(),
            self.compositor.clone(),
            self.shm.clone(),
        ) else {
            return;
        };
        let image = self.cursor.image();
        let bytes = image.argb_bytes();
        let Ok(mut file) = create_memfd(bytes.len()) else {
            return;
        };
        if file.seek(SeekFrom::Start(0)).is_err()
            || file.write_all(&bytes).is_err()
            || file.flush().is_err()
        {
            return;
        }
        let pool = shm.create_pool(file.as_fd(), bytes.len() as i32, qh, ());
        let buffer = pool.create_buffer(
            0,
            image.width as i32,
            image.height as i32,
            (image.width * 4) as i32,
            wl_shm::Format::Argb8888,
            qh,
            (),
        );
        let surface = match self.cursor_surface.as_ref() {
            Some(surface) => surface.clone(),
            None => {
                let surface = compositor.create_surface(qh, ());
                self.cursor_surface = Some(surface.clone());
                surface
            }
        };
        surface.attach(Some(&buffer), 0, 0);
        surface.damage(0, 0, image.width as i32, image.height as i32);
        surface.commit();
        pointer.set_cursor(self.pointer_serial, Some(&surface), image.hot_x, image.hot_y);
        if let Some(old) = self.cursor_buffer.take() {
            old.destroy();
        }
        if let Some(old) = self.cursor_pool.take() {
            old.destroy();
        }
        self.cursor_buffer = Some(buffer);
        self.cursor_pool = Some(pool);
        self.cursor_file = Some(file);
        self.cursor_applied = Some(self.cursor);
    }

    fn init_xdg(&mut self, qh: &QueueHandle<State>) {
        let Some(wm_base) = self.wm_base.as_ref() else {
            return;
        };
        let Some(compositor) = self.compositor.as_ref() else {
            return;
        };
        if self.surface.is_some() {
            return;
        }
        let surface = compositor.create_surface(qh, ());
        let xdg_surface = wm_base.get_xdg_surface(&surface, qh, ());
        let toplevel = xdg_surface.get_toplevel(qh, ());
        toplevel.set_title(self.title.clone());
        if let Some(app_id) = &self.app_id {
            toplevel.set_app_id(app_id.clone());
        }
        surface.commit();
        self.surface = Some(surface);
        self.xdg = Some((xdg_surface, toplevel));
    }
}

impl WaylandWindow {
    /// Connect and create a configured toplevel of the requested buffer size.
    pub fn open(title: &str, width: u32, height: u32) -> Result<WaylandWindow, String> {
        WaylandWindow::open_with_app_id(title, "", width, height)
    }

    /// Like `open`, but advertise an xdg app_id (a page surface uses
    /// `page_surface_app_id(window_id)`).
    pub fn open_with_app_id(
        title: &str,
        app_id: &str,
        width: u32,
        height: u32,
    ) -> Result<WaylandWindow, String> {
        if width == 0 || height == 0 {
            return Err("window dimensions must be non-zero".into());
        }
        let conn = Connection::connect_to_env().map_err(|e| e.to_string())?;
        let mut event_queue = conn.new_event_queue();
        let qh = event_queue.handle();
        let display = conn.display();
        display.get_registry(&qh, ());

        let mut state = State::new(title, width, height).with_app_id(app_id);
        event_queue
            .roundtrip(&mut state)
            .map_err(|e| e.to_string())?;
        for _ in 0..8 {
            if state.configured || !state.running {
                break;
            }
            event_queue
                .roundtrip(&mut state)
                .map_err(|e| e.to_string())?;
        }
        if !state.configured {
            return Err("the compositor did not configure the window".into());
        }
        Ok(WaylandWindow { event_queue, state })
    }

    /// Change the toplevel title (a window mode switch updates it).
    pub fn set_title(&mut self, title: &str) -> Result<(), String> {
        if let Some((_, toplevel)) = self.state.xdg.as_ref() {
            toplevel.set_title(title.to_string());
        }
        self.state.title = title.to_string();
        if let Some(surface) = self.state.surface.as_ref() {
            surface.commit();
        }
        self.event_queue.dispatch_pending(&mut self.state)
            .map_err(|e| e.to_string())?;
        self.event_queue.flush().map_err(|e| e.to_string())
    }

    /// Change the toplevel app_id (solo page surface vs coordinator).
    pub fn set_app_id(&mut self, app_id: &str) -> Result<(), String> {
        if let Some((_, toplevel)) = self.state.xdg.as_ref() {
            toplevel.set_app_id(app_id.to_string());
        }
        self.state.app_id = if app_id.is_empty() {
            None
        } else {
            Some(app_id.to_string())
        };
        if let Some(surface) = self.state.surface.as_ref() {
            surface.commit();
        }
        self.event_queue.dispatch_pending(&mut self.state)
            .map_err(|e| e.to_string())?;
        self.event_queue.flush().map_err(|e| e.to_string())
    }

    /// Set the pointer picture the compositor shows while it is over the surface.
    pub fn set_cursor(&mut self, cursor: Cursor) -> Result<(), String> {
        let qh = self.event_queue.handle();
        self.state.set_cursor(cursor, &qh);
        self.event_queue
            .dispatch_pending(&mut self.state)
            .map_err(|e| e.to_string())?;
        self.event_queue.flush().map_err(|e| e.to_string())
    }

    /// Present a painted CPU frame as one shm buffer.
    pub fn present(&mut self, frame: &FrameBuffer) -> Result<(), String> {
        let full = Rect::new(0, 0, frame.width() as i32, frame.height() as i32);
        self.present_damage(frame, full)
    }

    /// Present a frame with full-buffer damage.
    ///
    /// One wl_shm buffer/pool is kept per window size and rewritten after the
    /// previous frame has been released; a new buffer is allocated only when
    /// the frame size changes. The whole buffer is damaged on every commit: the
    /// pixels are rewritten in place and the JawnOS compositor does not repaint
    /// a wl_buffer replaced by a new one on the same xdg surface. The `damage`
    /// argument is kept for callers that track dirty rects; the whole frame is
    /// sent.
    pub fn present_damage(&mut self, frame: &FrameBuffer, damage: Rect) -> Result<(), String> {
        if !self.state.running || !self.state.configured {
            return Err("window is not configured".into());
        }
        let _ = damage;
        // The whole buffer is rewritten and re-attached on every present, so
        // mark all of it damaged.
        let damage = Rect::new(0, 0, self.state.width as i32, self.state.height as i32);
        if damage.is_empty() {
            return Ok(());
        }
        if frame.width() != self.state.width || frame.height() != self.state.height {
            return Err(format!(
                "frame {}x{} does not match window {}x{}",
                frame.width(),
                frame.height(),
                self.state.width,
                self.state.height
            ));
        }
        self.event_queue
            .dispatch_pending(&mut self.state)
            .map_err(|e| e.to_string())?;
        if self.state.in_flight {
            return Err("the previous buffer has not been released".into());
        }
        let surface = self
            .state
            .surface
            .as_ref()
            .ok_or_else(|| "window has no surface".to_string())?;
        let shm_global = self
            .state
            .shm
            .as_ref()
            .ok_or_else(|| "wl_shm is unavailable".to_string())?;
        let buffer = ShmBuffer::from_frame(frame);
        let reuse = !self.state.needs_buffer_alloc(buffer.width, buffer.height);
        if reuse {
            if let Some(file) = self.state.file.as_mut() {
                file.seek(SeekFrom::Start(0))
                    .map_err(|e| e.to_string())?;
                file.write_all(&buffer.bytes)
                    .map_err(|e| e.to_string())?;
                file.flush().map_err(|e| e.to_string())?;
            }
        } else {
            if let Some(old) = self.state.buffer.take() {
                old.destroy();
            }
            if let Some(old_pool) = self.state.pool.take() {
                old_pool.destroy();
            }
            let mut file = create_memfd(buffer.byte_len())?;
            file.seek(SeekFrom::Start(0))
                .map_err(|e| e.to_string())?;
            file.write_all(&buffer.bytes)
                .map_err(|e| e.to_string())?;
            file.flush().map_err(|e| e.to_string())?;
            let qh: QueueHandle<State> = self.event_queue.handle();
            let pool = shm_global.create_pool(file.as_fd(), buffer.byte_len() as i32, &qh, ());
            let wl_buffer = pool.create_buffer(
                0,
                buffer.width as i32,
                buffer.height as i32,
                buffer.stride as i32,
                wl_shm::Format::Argb8888,
                &qh,
                (),
            );
            self.state.buffer = Some(wl_buffer);
            self.state.pool = Some(pool);
            self.state.file = Some(file);
            self.state.buffer_size = (buffer.width, buffer.height);
        }
        let wl_buffer = self
            .state
            .buffer
            .as_ref()
            .ok_or_else(|| "window has no buffer".to_string())?;
        surface.attach(Some(wl_buffer), 0, 0);
        surface.damage(damage.x, damage.y, damage.width, damage.height);
        surface.commit();
        self.state.in_flight = true;
        self.event_queue.flush().map_err(|e| e.to_string())
    }

    /// Dispatch any events already queued without blocking.
    pub fn dispatch(&mut self) -> Result<usize, String> {
        self.event_queue
            .dispatch_pending(&mut self.state)
            .map_err(|e| e.to_string())
    }

    /// Wait up to `timeout` for Wayland events and dispatch them.
    ///
    /// `None` blocks until an event arrives; `Some(Duration::ZERO)` polls.
    /// Returns the number of events dispatched (0 when the timeout elapsed).
    pub fn poll(&mut self, timeout: Option<Duration>) -> Result<usize, String> {
        self.poll_extra(timeout, None).map(|(dispatched, _)| dispatched)
    }

    /// Like `poll`, but also waits on one extra file descriptor (for example a
    /// live bridge's stdout) and reports whether it became readable. Waiting on
    /// both keeps a live stream from needing a wakeup timer while idle.
    pub fn poll_extra(
        &mut self,
        timeout: Option<Duration>,
        extra: Option<RawFd>,
    ) -> Result<(usize, bool), String> {
        let dispatched = self
            .event_queue
            .dispatch_pending(&mut self.state)
            .map_err(|e| e.to_string())?;
        if dispatched > 0 {
            return Ok((dispatched, false));
        }
        self.event_queue.flush().map_err(|e| e.to_string())?;
        let Some(guard) = self.event_queue.prepare_read() else {
            let dispatched = self
                .event_queue
                .dispatch_pending(&mut self.state)
                .map_err(|e| e.to_string())?;
            return Ok((dispatched, false));
        };
        let timeout_ms = match timeout {
            None => -1,
            Some(duration) => duration.as_millis().min(i32::MAX as u128) as i32,
        };
        let mut pfds = [
            libc::pollfd {
                fd: guard.connection_fd().as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            },
            libc::pollfd {
                fd: extra.unwrap_or(-1),
                events: libc::POLLIN | libc::POLLHUP,
                revents: 0,
            },
        ];
        let count = if extra.is_some() { 2 } else { 1 };
        let rc = loop {
            let rc = unsafe { libc::poll(pfds.as_mut_ptr(), count, timeout_ms) };
            if rc < 0
                && std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted
            {
                continue;
            }
            break rc;
        };
        if rc < 0 {
            return Err(format!(
                "poll failed: {}",
                std::io::Error::last_os_error()
            ));
        }
        if rc == 0 {
            return Ok((0, false));
        }
        let extra_ready = extra.is_some()
            && (pfds[1].revents & (libc::POLLIN | libc::POLLHUP)) != 0;
        let wayland_ready = (pfds[0].revents
            & (libc::POLLIN | libc::POLLHUP | libc::POLLERR))
            != 0;
        if !wayland_ready {
            // Dropping the guard cancels the prepared read; the extra fd woke us.
            drop(guard);
            return Ok((0, extra_ready));
        }
        guard.read().map_err(|e| e.to_string())?;
        let dispatched = self
            .event_queue
            .dispatch_pending(&mut self.state)
            .map_err(|e| e.to_string())?;
        Ok((dispatched, extra_ready))
    }

    pub fn is_running(&self) -> bool {
        self.state.running
    }

    pub fn is_configured(&self) -> bool {
        self.state.configured
    }

    /// True while a committed buffer has not received its release event yet.
    pub fn is_in_flight(&self) -> bool {
        self.state.in_flight
    }

    /// A configure event changed the surface size; returns it once.
    pub fn take_resize(&mut self) -> Option<(u32, u32)> {
        if !self.state.size_changed {
            return None;
        }
        self.state.size_changed = false;
        Some((self.state.width, self.state.height))
    }

    pub fn width(&self) -> u32 {
        self.state.width
    }

    pub fn height(&self) -> u32 {
        self.state.height
    }

    /// Drain input events collected from the Wayland seat.
    pub fn take_input(&mut self) -> Vec<InputEvent> {
        self.state.input_events.drain(..).collect()
    }

    /// Enable or disable the compositor's text-input/IME object with focus.
    pub fn set_ime_active(&mut self, active: bool) -> Result<(), String> {
        if !self.state.set_ime_active(active) {
            return Ok(());
        }
        self.event_queue.flush().map_err(|e| e.to_string())
    }
}

impl State {
    fn pointer_motion(&mut self, x: f64, y: f64) {
        let x = x.round() as i32;
        let y = y.round() as i32;
        self.pointer_pos = (x, y);
        self.input_events.push_back(InputEvent::pointer_move(x, y));
    }
}

/// The runnable host: a `Host` driven by one Wayland toplevel.
pub struct WaylandHost {
    window: WaylandWindow,
    host: Host,
}

impl WaylandHost {
    pub fn open(title: &str, width: u32, height: u32) -> Result<WaylandHost, String> {
        WaylandHost::open_with_app_id(title, "", width, height)
    }

    pub fn open_with_app_id(
        title: &str,
        app_id: &str,
        width: u32,
        height: u32,
    ) -> Result<WaylandHost, String> {
        let window = WaylandWindow::open_with_app_id(title, app_id, width, height)?;
        let host = Host::new(window.width(), window.height());
        Ok(WaylandHost { window, host })
    }

    pub fn host(&self) -> &Host {
        &self.host
    }

    pub fn host_mut(&mut self) -> &mut Host {
        &mut self.host
    }

    pub fn window(&self) -> &WaylandWindow {
        &self.window
    }

    /// Update the toplevel title and app_id together (per-window mode switch).
    pub fn set_window_identity(&mut self, title: &str, app_id: &str) -> Result<(), String> {
        self.window.set_title(title)?;
        self.window.set_app_id(app_id)?;
        Ok(())
    }

    /// Drain input events collected from the Wayland seat into the host.
    pub fn pump_input(&mut self) -> usize {
        let events = self.window.take_input();
        let count = events.len();
        for event in events {
            self.host.input(event);
        }
        let _ = self.window.set_ime_active(self.host.ime_active());
        count
    }

    /// Take the next Manager action produced by input, if any.
    pub fn take_action(&mut self) -> Option<UiAction> {
        self.host.take_action()
    }

    pub fn take_actions(&mut self) -> Vec<UiAction> {
        self.host.take_actions()
    }

    fn poll_and_input_extra(
        &mut self,
        timeout: Option<Duration>,
        extra: Option<RawFd>,
    ) -> Result<(usize, bool), String> {
        let (dispatched, extra_ready) = self.window.poll_extra(timeout, extra)?;
        self.pump_input();
        Ok((dispatched, extra_ready))
    }

    fn poll_and_input(&mut self, timeout: Option<Duration>) -> Result<usize, String> {
        Ok(self.poll_and_input_extra(timeout, None)?.0)
    }

    /// Render and present one frame if the scene changed; false when idle.
    pub fn present_if_needed(&mut self) -> Result<bool, String> {
        if let Some((width, height)) = self.window.take_resize() {
            self.host.resize(width, height);
        }
        if !self.window.is_running() || !self.host.needs_frame() {
            return Ok(false);
        }
        while self.window.is_in_flight() && self.window.is_running() {
            self.window.poll(None)?;
            self.pump_input();
        }
        if let Some((width, height)) = self.window.take_resize() {
            self.host.resize(width, height);
        }
        if !self.window.is_running() || !self.window.is_configured() {
            return Ok(false);
        }
        let Some(damage) = self.host.render() else {
            return Ok(false);
        };
        self.window.present_damage(self.host.frame(), damage)?;
        Ok(true)
    }

    /// Poll events (up to `timeout`), feed input, apply resize and present if
    /// needed. Returns the number of Wayland events dispatched.
    pub fn pump(&mut self, timeout: Option<Duration>) -> Result<usize, String> {
        let events = self.poll_and_input(timeout)?;
        if let Some((width, height)) = self.window.take_resize() {
            self.host.resize(width, height);
        }
        self.present_if_needed()?;
        Ok(events)
    }

    /// Like `pump`, but also waits on one extra descriptor (a live bridge's
    /// stdout) and reports whether it became readable, without adding a
    /// wakeup timer while the screen is idle.
    pub fn pump_with_fd(
        &mut self,
        timeout: Option<Duration>,
        fd: RawFd,
    ) -> Result<(usize, bool), String> {
        let (events, ready) = self.poll_and_input_extra(timeout, Some(fd))?;
        if let Some((width, height)) = self.window.take_resize() {
            self.host.resize(width, height);
        }
        self.present_if_needed()?;
        Ok((events, ready))
    }

    /// Run the event loop until the toplevel closes, or for `seconds` when set.
    ///
    /// Idle waits block on the Wayland socket, so an unchanged scene produces
    /// no frames.
    pub fn run(&mut self, seconds: Option<f32>) -> Result<(), String> {
        let deadline = seconds.map(|s| Instant::now() + Duration::from_secs_f32(s.max(0.0)));
        if let Some((width, height)) = self.window.take_resize() {
            self.host.resize(width, height);
        }
        self.present_if_needed()?;
        while self.window.is_running() {
            match deadline {
                Some(deadline) => {
                    let now = Instant::now();
                    if now >= deadline {
                        break;
                    }
                    let events = self.poll_and_input(Some(deadline - now))?;
                    if events == 0 && Instant::now() >= deadline {
                        break;
                    }
                }
                None => {
                    self.poll_and_input(None)?;
                }
            }
            if !self.window.is_running() {
                break;
            }
            if let Some((width, height)) = self.window.take_resize() {
                self.host.resize(width, height);
            }
            self.present_if_needed()?;
        }
        Ok(())
    }
}

impl Dispatch<wl_registry::WlRegistry, ()> for State {
    fn event(
        state: &mut Self,
        registry: &wl_registry::WlRegistry,
        event: wl_registry::Event,
        _: &(),
        _: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        if let wl_registry::Event::Global {
            name,
            interface,
            version,
        } = event
        {
            match interface.as_str() {
                "wl_compositor" => {
                    state.compositor = Some(registry.bind::<wl_compositor::WlCompositor, _, _>(
                        name,
                        version.min(4),
                        qh,
                        (),
                    ));
                }
                "wl_shm" => {
                    state.shm = Some(registry.bind::<wl_shm::WlShm, _, _>(
                        name,
                        version.min(1),
                        qh,
                        (),
                    ));
                }
                "xdg_wm_base" => {
                    state.wm_base = Some(registry.bind::<xdg_wm_base::XdgWmBase, _, _>(
                        name,
                        version.min(1),
                        qh,
                        (),
                    ));
                }
                "wl_seat" => {
                    state.seat = Some(registry.bind::<wl_seat::WlSeat, _, _>(
                        name,
                        version.min(5),
                        qh,
                        (),
                    ));
                    state.ensure_text_input(qh);
                }
                "zwp_text_input_manager_v3" => {
                    state.text_input_manager = Some(
                        registry.bind::<zwp_text_input_manager_v3::ZwpTextInputManagerV3, _, _>(
                            name,
                            version.min(1),
                            qh,
                            (),
                        ),
                    );
                    state.ensure_text_input(qh);
                }
                _ => {}
            }
            state.init_xdg(qh);
        }
    }
}

impl Dispatch<xdg_wm_base::XdgWmBase, ()> for State {
    fn event(
        _state: &mut Self,
        wm_base: &xdg_wm_base::XdgWmBase,
        event: xdg_wm_base::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if let xdg_wm_base::Event::Ping { serial } = event {
            wm_base.pong(serial);
        }
    }
}

impl Dispatch<xdg_surface::XdgSurface, ()> for State {
    fn event(
        state: &mut Self,
        xdg_surface: &xdg_surface::XdgSurface,
        event: xdg_surface::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if let xdg_surface::Event::Configure { serial, .. } = event {
            xdg_surface.ack_configure(serial);
            state.configured = true;
        }
    }
}

impl Dispatch<xdg_toplevel::XdgToplevel, ()> for State {
    fn event(
        state: &mut Self,
        _toplevel: &xdg_toplevel::XdgToplevel,
        event: xdg_toplevel::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        match event {
            xdg_toplevel::Event::Configure { width, height, .. } => {
                state.apply_configure(width, height);
            }
            xdg_toplevel::Event::Close => {
                state.running = false;
            }
            _ => {}
        }
    }
}

impl Dispatch<wl_buffer::WlBuffer, ()> for State {
    fn event(
        state: &mut Self,
        _buffer: &wl_buffer::WlBuffer,
        event: wl_buffer::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if let wl_buffer::Event::Release = event {
            state.release_buffer();
        }
    }
}

impl Dispatch<wl_seat::WlSeat, ()> for State {
    fn event(
        state: &mut Self,
        seat: &wl_seat::WlSeat,
        event: wl_seat::Event,
        _: &(),
        _: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        if let wl_seat::Event::Capabilities { capabilities } = event {
            let caps = match capabilities {
                WEnum::Value(value) => value,
                _ => return,
            };
            if caps.contains(wl_seat::Capability::Pointer) && state.pointer.is_none() {
                state.pointer = Some(seat.get_pointer(qh, ()));
            }
            if caps.contains(wl_seat::Capability::Keyboard) && state.keyboard.is_none() {
                state.keyboard = Some(seat.get_keyboard(qh, ()));
            }
            if caps.contains(wl_seat::Capability::Touch) && state.touch.is_none() {
                state.touch = Some(seat.get_touch(qh, ()));
            }
        }
    }
}

impl Dispatch<wl_pointer::WlPointer, ()> for State {
    fn event(
        state: &mut Self,
        _pointer: &wl_pointer::WlPointer,
        event: wl_pointer::Event,
        _: &(),
        _: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        match event {
            wl_pointer::Event::Enter {
                serial,
                surface_x,
                surface_y,
                ..
            } => {
                state.pointer_serial = serial;
                state.cursor_applied = None;
                state.pointer_motion(surface_x, surface_y);
                state.apply_cursor(qh);
            }
            wl_pointer::Event::Leave { .. } => {
                state.pointer_serial = 0;
                state.cursor_applied = None;
            }
            wl_pointer::Event::Motion {
                surface_x,
                surface_y,
                ..
            } => {
                state.pointer_motion(surface_x, surface_y);
            }
            wl_pointer::Event::Button {
                button,
                state: button_state,
                ..
            } => {
                let pressed = matches!(
                    button_state,
                    WEnum::Value(wl_pointer::ButtonState::Pressed)
                );
                let (x, y) = state.pointer_pos;
                state.input_events.push_back(InputEvent::pointer_button(
                    x,
                    y,
                    PointerButton::from_evdev(button),
                    pressed,
                ));
            }
            wl_pointer::Event::Axis { axis, value, .. } => {
                let (dx, dy) = match axis {
                    WEnum::Value(wl_pointer::Axis::HorizontalScroll) => {
                        (value.round() as i32, 0)
                    }
                    WEnum::Value(wl_pointer::Axis::VerticalScroll) => {
                        (0, value.round() as i32)
                    }
                    _ => (0, 0),
                };
                let (x, y) = state.pointer_pos;
                state.input_events.push_back(InputEvent::PointerAxis {
                    x,
                    y,
                    dx,
                    dy,
                });
            }
            _ => {}
        }
    }
}

impl Dispatch<wl_keyboard::WlKeyboard, ()> for State {
    fn event(
        state: &mut Self,
        _keyboard: &wl_keyboard::WlKeyboard,
        event: wl_keyboard::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        match event {
            wl_keyboard::Event::Key {
                key,
                state: key_state,
                ..
            } => {
                let pressed = matches!(
                    key_state,
                    WEnum::Value(wl_keyboard::KeyState::Pressed)
                );
                let key = key_from_evdev(key, state.modifiers.shift);
                state.input_events.push_back(InputEvent::Key {
                    key,
                    pressed,
                    modifiers: state.modifiers,
                });
            }
            wl_keyboard::Event::Modifiers {
                mods_depressed, ..
            } => {
                state.modifiers = Modifiers::from_xkb_mask(mods_depressed);
            }
            _ => {}
        }
    }
}

impl Dispatch<wl_touch::WlTouch, ()> for State {
    fn event(
        state: &mut Self,
        _touch: &wl_touch::WlTouch,
        event: wl_touch::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        match event {
            wl_touch::Event::Down { id, x, y, .. } => {
                state.pointer_motion(x, y);
                let (px, py) = state.pointer_pos;
                state.input_events.push_back(InputEvent::Touch {
                    id: id as i32,
                    x: px,
                    y: py,
                    phase: TouchPhase::Down,
                });
            }
            wl_touch::Event::Motion { id, x, y, .. } => {
                state.pointer_motion(x, y);
                let (px, py) = state.pointer_pos;
                state.input_events.push_back(InputEvent::Touch {
                    id: id as i32,
                    x: px,
                    y: py,
                    phase: TouchPhase::Move,
                });
            }
            wl_touch::Event::Up { id, .. } => {
                let (px, py) = state.pointer_pos;
                state.input_events.push_back(InputEvent::Touch {
                    id: id as i32,
                    x: px,
                    y: py,
                    phase: TouchPhase::Up,
                });
            }
            wl_touch::Event::Cancel => {
                let (px, py) = state.pointer_pos;
                state.input_events.push_back(InputEvent::Touch {
                    id: 0,
                    x: px,
                    y: py,
                    phase: TouchPhase::Cancel,
                });
            }
            _ => {}
        }
    }
}

impl Dispatch<zwp_text_input_v3::ZwpTextInputV3, ()> for State {
    fn event(
        state: &mut Self,
        _text_input: &zwp_text_input_v3::ZwpTextInputV3,
        event: zwp_text_input_v3::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        match event {
            zwp_text_input_v3::Event::PreeditString { text, .. } => {
                state.ime_preedit = text.unwrap_or_default();
            }
            zwp_text_input_v3::Event::CommitString { text } => {
                state.ime_commit = text.unwrap_or_default();
            }
            zwp_text_input_v3::Event::Done { .. } => {
                let preedit = std::mem::take(&mut state.ime_preedit);
                let commit = std::mem::take(&mut state.ime_commit);
                state
                    .input_events
                    .push_back(InputEvent::Preedit { text: preedit });
                if !commit.is_empty() {
                    state
                        .input_events
                        .push_back(InputEvent::Text { text: commit });
                }
            }
            _ => {}
        }
    }
}

delegate_noop!(State: ignore zwp_text_input_manager_v3::ZwpTextInputManagerV3);
delegate_noop!(State: ignore wl_compositor::WlCompositor);
delegate_noop!(State: ignore wl_surface::WlSurface);
delegate_noop!(State: ignore wl_shm::WlShm);
delegate_noop!(State: ignore wl_shm_pool::WlShmPool);

fn create_memfd(len: usize) -> Result<File, String> {
    let name = b"jawn-ui-shm\0";
    let fd = unsafe { libc::memfd_create(name.as_ptr() as *const libc::c_char, 0) };
    if fd < 0 {
        return Err(format!(
            "memfd_create failed: {}",
            std::io::Error::last_os_error()
        ));
    }
    let file = unsafe { File::from_raw_fd(fd) };
    file.set_len(len as u64).map_err(|e| e.to_string())?;
    Ok(file)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn configure_updates_size_and_ignores_zero() {
        let mut state = State::new("test", 320, 200);
        state.apply_configure(0, 0);
        assert_eq!((state.width, state.height), (320, 200));
        assert!(!state.size_changed);

        state.apply_configure(640, 480);
        assert_eq!((state.width, state.height), (640, 480));
        assert!(state.size_changed);

        state.apply_configure(640, 480);
        assert_eq!((state.width, state.height), (640, 480));
    }

    #[test]
    fn page_surface_app_id_prefixes_and_normalises() {
        assert_eq!(
            page_surface_app_id("window_10"),
            "jawnos-window:window_10"
        );
        assert_eq!(
            page_surface_app_id("  window 10 \n"),
            "jawnos-window:window_10"
        );
        assert_eq!(page_surface_app_id("   "), "");
        let state = State::new("test", 320, 200)
            .with_app_id(&page_surface_app_id("window_10"));
        assert_eq!(state.app_id.as_deref(), Some("jawnos-window:window_10"));
        let state = State::new("test", 320, 200).with_app_id("");
        assert!(state.app_id.is_none());
    }

    #[test]
    fn a_same_size_present_reuses_the_buffer_and_a_resize_allocates() {
        let mut state = State::new("test", 320, 200);
        assert!(state.needs_buffer_alloc(320, 200), "no buffer yet");
        state.buffer_size = (320, 200);
        assert!(!state.needs_buffer_alloc(320, 200));
        assert!(state.needs_buffer_alloc(640, 200), "a resize allocates");
    }

    #[test]
    fn releasing_a_buffer_clears_the_in_flight_flag_and_keeps_it_mapped() {
        let mut state = State::new("test", 320, 200);
        // A pool cannot be constructed without a connection; the host state
        // transition only clears the in-flight flag and keeps the buffer for
        // the next present to replace.
        state.in_flight = true;
        state.release_buffer();
        assert!(!state.in_flight);
    }
}

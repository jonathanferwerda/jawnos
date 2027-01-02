//! `jawn-web`: render an HTML/CSS document with JawnOS's own web engine.
//!
//!   jawn-web render [--width N] [--height N] [--out FILE] [--url URL] [--runtime NAME]
//!                   [--settle-ms N] [FILE]
//!   jawn-web host   [--width N] [--height N] [--seconds N] [--title TEXT] [--url URL]
//!                   [--runtime NAME] [--first-party] [--route-bridge] [FILE]
//!   jawn-web --content-process --ipc-stdio --site ORIGIN --profile PROFILE
//!                   [--sandbox NAME] [--no-network] [--no-route-bridge]
//!                   [--read-root PATH] [--write-root PATH] [--device NAME]
//!
//! `render` writes a binary PPM (to stdout without `--out`). `host` presents the
//! page in one Wayland toplevel (or an X11 window when the session is X11 and
//! the `x11` feature is built) through `jawn-ui`'s host adapter and stays
//! until the window closes or `--seconds` runs out. A missing FILE (or `-`)
//! reads the HTML from stdin.
//!
//! Scripts run only when `--runtime` selects `jawnjs` and `--url` supplies the
//! page origin. The standalone host
//! defaults to the untrusted web-content policy; `--first-party` opts into the
//! trusted Manager policy and `--route-bridge` (first-party only) installs the
//! typed `jawnos.route` bridge through the house Perl transport. The Wayland
//! event loop pumps due timers, XHR/WebSocket events and animation frames,
//! sleeping to the next wakeup (zero frames when the page is idle).

use std::io::{self, Read, Write};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use jawn_ui::{Color, FrameBuffer};

fn usage() {
    println!(
        "usage: jawn-web [render|host] [--width N] [--height N] [--out FILE] \
         [--seconds N] [--settle-ms N] [--title TEXT] [--runtime NAME] [--url URL] \
         [--first-party] [--route-bridge] [--content-view --app-id ID] \
         [--window-id ID] [--rect X,Y,W,H] [FILE]"
    );
}

fn parse_dim(flag: &str, value: &str) -> u32 {
    match value.parse() {
        Ok(v) if v > 0 => v,
        _ => {
            eprintln!("jawn-web: {flag} wants a positive integer");
            std::process::exit(2);
        }
    }
}

/// Diagnostic heap/RSS line when `JAWN_WEB_STATS` is set (job 00000418).
fn print_stats(runtime: &dyn jawn_web::JsRuntime, tag: &str) {
    if std::env::var("JAWN_WEB_STATS").is_err() {
        return;
    }
    let (objects, bytes) = runtime.heap_stats();
    let (slots, capacity) = runtime.heap_slots();
    let rss_kb = std::fs::read_to_string("/proc/self/statm")
        .ok()
        .and_then(|stat| {
            stat.split_whitespace()
                .nth(1)
                .and_then(|v| v.parse::<usize>().ok())
        })
        .map(|pages| pages * 4)
        .unwrap_or(0);
    eprintln!(
        "jawn-web: stats {tag}: heap_objects={objects} heap_bytes={bytes} heap_slots={slots} heap_capacity={capacity} rss_kb={rss_kb}"
    );
}

fn unix_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn read_html(file: Option<&str>) -> io::Result<String> {
    match file {
        Some(path) if path != "-" => std::fs::read_to_string(path),
        _ => {
            let mut html = String::new();
            io::stdin().read_to_string(&mut html)?;
            Ok(html)
        }
    }
}

fn ppm(frame: &jawn_ui::FrameBuffer) -> Vec<u8> {
    let (width, height) = (frame.width(), frame.height());
    let mut out = Vec::with_capacity((width * height * 3) as usize + 32);
    let header = format!("P6\n{} {}\n255\n", width, height);
    out.extend_from_slice(header.as_bytes());
    for y in 0..height {
        for x in 0..width {
            let Color { r, g, b, .. } = frame.pixel(x as i32, y as i32);
            out.extend_from_slice(&[r, g, b]);
        }
    }
    out
}

/// Present `frame`, waiting briefly for the compositor to release the previous
/// buffer. A configure/resize from the compositor can arrive right after the
/// first present while that buffer is still in flight; presenting again then
/// is backpressure, not a fatal error.
/// The desktop window the host presents into: a Wayland toplevel by default,
/// or an X11 window on an X11 session (the laptop's XFCE).
enum DesktopWindow {
    #[cfg(feature = "wayland")]
    Wayland(jawn_ui::WaylandWindow),
    #[cfg(feature = "x11")]
    X11(jawn_ui::X11Window),
}

impl DesktopWindow {
    fn wants_x11() -> bool {
        let wayland = std::env::var_os("WAYLAND_DISPLAY")
            .map(|value| !value.is_empty())
            .unwrap_or(false);
        let display = std::env::var_os("DISPLAY")
            .map(|value| !value.is_empty())
            .unwrap_or(false);
        !wayland && display
    }

    fn open(title: &str, width: u32, height: u32) -> Result<DesktopWindow, String> {
        Self::open_with_app_id(title, "", width, height)
    }

    fn open_with_app_id(
        title: &str,
        app_id: &str,
        width: u32,
        height: u32,
    ) -> Result<DesktopWindow, String> {
        #[cfg(all(feature = "wayland", feature = "x11"))]
        {
            if Self::wants_x11() {
                return Ok(DesktopWindow::X11(jawn_ui::X11Window::open_with_app_id(
                    title, app_id, width, height,
                )?));
            }
            return Ok(DesktopWindow::Wayland(if app_id.is_empty() {
                jawn_ui::WaylandWindow::open(title, width, height)?
            } else {
                jawn_ui::WaylandWindow::open_with_app_id(title, app_id, width, height)?
            }));
        }
        #[cfg(all(feature = "x11", not(feature = "wayland")))]
        {
            let _ = app_id;
            return Ok(DesktopWindow::X11(jawn_ui::X11Window::open(
                title, width, height,
            )?));
        }
        #[cfg(all(feature = "wayland", not(feature = "x11")))]
        {
            return Ok(DesktopWindow::Wayland(if app_id.is_empty() {
                jawn_ui::WaylandWindow::open(title, width, height)?
            } else {
                jawn_ui::WaylandWindow::open_with_app_id(title, app_id, width, height)?
            }));
        }
        #[cfg(not(any(feature = "wayland", feature = "x11")))]
        {
            let _ = (title, app_id, width, height);
            Err("jawn-web host was built without a window backend (wayland or x11)".into())
        }
    }

    fn present(&mut self, frame: &jawn_ui::FrameBuffer) -> Result<(), String> {
        match self {
            #[cfg(feature = "wayland")]
            DesktopWindow::Wayland(window) => window.present(frame),
            #[cfg(feature = "x11")]
            DesktopWindow::X11(window) => window.present(frame),
        }
    }

    fn poll(&mut self, timeout: Option<Duration>) -> Result<usize, String> {
        match self {
            #[cfg(feature = "wayland")]
            DesktopWindow::Wayland(window) => window.poll(timeout),
            #[cfg(feature = "x11")]
            DesktopWindow::X11(window) => window.poll(timeout),
        }
    }

    fn is_running(&self) -> bool {
        match self {
            #[cfg(feature = "wayland")]
            DesktopWindow::Wayland(window) => window.is_running(),
            #[cfg(feature = "x11")]
            DesktopWindow::X11(window) => window.is_running(),
        }
    }

    fn is_in_flight(&self) -> bool {
        match self {
            #[cfg(feature = "wayland")]
            DesktopWindow::Wayland(window) => window.is_in_flight(),
            #[cfg(feature = "x11")]
            DesktopWindow::X11(window) => window.is_in_flight(),
        }
    }

    fn take_resize(&mut self) -> Option<(u32, u32)> {
        match self {
            #[cfg(feature = "wayland")]
            DesktopWindow::Wayland(window) => window.take_resize(),
            #[cfg(feature = "x11")]
            DesktopWindow::X11(window) => window.take_resize(),
        }
    }

    fn take_input(&mut self) -> Vec<jawn_ui::InputEvent> {
        match self {
            #[cfg(feature = "wayland")]
            DesktopWindow::Wayland(window) => window.take_input(),
            #[cfg(feature = "x11")]
            DesktopWindow::X11(window) => window.take_input(),
        }
    }

    fn set_cursor(&mut self, cursor: jawn_ui::Cursor) -> Result<(), String> {
        match self {
            #[cfg(feature = "wayland")]
            DesktopWindow::Wayland(window) => window.set_cursor(cursor),
            #[cfg(feature = "x11")]
            DesktopWindow::X11(window) => window.set_cursor(cursor),
        }
    }

    fn width(&self) -> u32 {
        match self {
            #[cfg(feature = "wayland")]
            DesktopWindow::Wayland(window) => window.width(),
            #[cfg(feature = "x11")]
            DesktopWindow::X11(window) => window.width(),
        }
    }

    fn height(&self) -> u32 {
        match self {
            #[cfg(feature = "wayland")]
            DesktopWindow::Wayland(window) => window.height(),
            #[cfg(feature = "x11")]
            DesktopWindow::X11(window) => window.height(),
        }
    }

    /// Whether the window backend can block on an extra fd (the content child's
    /// exit fd) alongside the display fd. Only the Wayland `poll_extra` wait does;
    /// X11 and the no-backend fallback use the timed health poll.
    #[allow(unreachable_code)]
    fn supports_child_exit_fd(&self) -> bool {
        #[cfg(feature = "wayland")]
        if let DesktopWindow::Wayland(_) = self {
            return true;
        }
        {
            false
        }
    }

    /// Wait for window/input events up to `timeout`. On Wayland, `child_fd` is also
    /// waited on (POLLIN/POLLHUP) so a content-child exit wakes the loop at once;
    /// other backends ignore it and use the ordinary timed poll.
    #[allow(unreachable_code)]
    fn poll_host(
        &mut self,
        timeout: Option<Duration>,
        child_fd: Option<i32>,
    ) -> Result<usize, String> {
        #[cfg(feature = "wayland")]
        if let DesktopWindow::Wayland(window) = self {
            return window
                .poll_extra(timeout, child_fd)
                .map(|(dispatched, _extra_ready)| dispatched);
        }
        #[cfg(feature = "x11")]
        if let DesktopWindow::X11(window) = self {
            let _ = child_fd; // X11 has no extra-fd wait; supports_child_exit_fd() is false.
            return window.poll(timeout);
        }
        {
            let _ = child_fd;
            self.poll(timeout)
        }
    }
}

fn present_frame(
    window: &mut DesktopWindow,
    frame: &jawn_ui::FrameBuffer,
) -> Result<(), String> {
    let deadline = Instant::now() + Duration::from_millis(500);
    while window.is_in_flight() && window.is_running() {
        let now = Instant::now();
        if now >= deadline {
            return Ok(());
        }
        let wait = (deadline - now).min(Duration::from_millis(16));
        window.poll(Some(wait))?;
    }
    if !window.is_running() {
        return Ok(());
    }
    match window.present(frame) {
        Ok(()) => Ok(()),
        Err(error) if error.contains("not been released") => Ok(()),
        Err(error) => Err(error),
    }
}

fn parse_rect_parts(value: &str) -> Option<(u32, u32)> {
    let parts: Vec<&str> = value.split(',').collect();
    if parts.len() != 4 {
        return None;
    }
    let mut nums = [0i64; 4];
    for (index, part) in parts.iter().enumerate() {
        nums[index] = part.trim().parse::<i64>().ok()?;
    }
    if nums[2] <= 0 || nums[3] <= 0 {
        return None;
    }
    Some((nums[2] as u32, nums[3] as u32))
}

fn parse_rect(value: &str) -> (u32, u32) {
    match parse_rect_parts(value) {
        Some(size) => size,
        None => {
            eprintln!("jawn-web: --rect wants X,Y,W,H");
            std::process::exit(2);
        }
    }
}

/// Throttle a repeating host error line so a page whose every pump turn
/// fails (for example a heap budget stop) cannot fill the host's stderr log:
/// a new message logs at once, and the same message logs at most once per
/// interval with the number of repeats it stood for.
struct LogThrottle {
    last: String,
    repeats: u64,
    last_log_ms: u64,
    logged: bool,
    interval_ms: u64,
}

impl LogThrottle {
    fn new(interval_ms: u64) -> LogThrottle {
        LogThrottle {
            last: String::new(),
            repeats: 0,
            last_log_ms: 0,
            logged: false,
            interval_ms,
        }
    }

    /// Record one occurrence at `now_ms`; returns the line to print, if any.
    fn record(&mut self, message: &str, now_ms: u64) -> Option<String> {
        if self.logged && message == self.last {
            self.repeats += 1;
            if now_ms.saturating_sub(self.last_log_ms) < self.interval_ms {
                return None;
            }
            let repeats = self.repeats;
            self.repeats = 0;
            self.last_log_ms = now_ms;
            return Some(format!(
                "{message} (repeated {repeats} more time(s) since the last line)"
            ));
        }
        self.last = message.to_string();
        self.repeats = 0;
        self.logged = true;
        self.last_log_ms = now_ms;
        Some(message.to_string())
    }
}

fn content_view_app_id(value: &str) -> String {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    if trimmed.starts_with(jawn_ui::PAGE_SURFACE_PREFIX) {
        trimmed.to_string()
    } else {
        jawn_ui::page_surface_app_id(trimmed)
    }
}

fn content_view_page_id(app_id: &str) -> String {
    app_id
        .trim()
        .strip_prefix(jawn_ui::PAGE_SURFACE_PREFIX)
        .unwrap_or(app_id.trim())
        .split_whitespace()
        .next()
        .unwrap_or("")
        .to_string()
}

/// The Wayland app_id (xdg identity) a host toplevel opens with, or '' when
/// the toplevel has no identity. A content-view row uses the page-surface
/// app_id (`--app-id`); `--window-id` names a plain window (for example the
/// desktop Manager view) so the compositor can remember its app and geometry.
fn host_window_identity(content_view: bool, content_app_id: &str, window_id: &str) -> String {
    if content_view {
        content_app_id.to_string()
    } else {
        window_id.trim().to_string()
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct PageRowState {
    found: bool,
    visible: bool,
    minimized: bool,
    width: u32,
    height: u32,
}

impl Default for PageRowState {
    fn default() -> Self {
        PageRowState {
            found: false,
            visible: true,
            minimized: false,
            width: 0,
            height: 0,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ViewAction {
    Close,
    Minimize,
    Fullscreen,
}

/// Read the bound page row from a compositor `list` line. A hidden, occluded,
/// minimized or off-desk row is not shown; an unreadable line keeps the view
/// visible instead of blanking it.
fn page_row_state(list_line: &str, page_id: &str) -> PageRowState {
    let screen = match jawn_ui::CoordinatorScreen::from_list_line(list_line) {
        Ok(screen) => screen,
        Err(_) => return PageRowState::default(),
    };
    let Some(row) = screen
        .rows
        .iter()
        .find(|row| row.kind == "page" && row.id == page_id)
    else {
        return PageRowState {
            found: false,
            visible: false,
            minimized: false,
            width: 0,
            height: 0,
        };
    };
    let visible = row.visible
        && !row.occluded
        && !row.minimized
        && row.desk == screen.active_desk;
    PageRowState {
        found: true,
        visible,
        minimized: row.minimized,
        width: row.rect.width.max(0) as u32,
        height: row.rect.height.max(0) as u32,
    }
}

fn take_json_string(input: &str) -> Option<(String, &str)> {
    let mut chars = input.char_indices();
    let (_, first) = chars.next()?;
    if first != '"' {
        return None;
    }
    let mut out = String::new();
    let mut escaped = false;
    for (index, ch) in chars {
        if escaped {
            out.push(ch);
            escaped = false;
            continue;
        }
        if ch == '\\' {
            escaped = true;
            continue;
        }
        if ch == '"' {
            return Some((out, &input[index + 1..]));
        }
        out.push(ch);
    }
    None
}

/// Parse a `page-actions` reply line into every queued `(id, action)` pair.
fn parse_actions_line(line: &str) -> Vec<(String, ViewAction)> {
    let mut out = Vec::new();
    for chunk in line.split("{\"id\":").skip(1) {
        let Some((id, rest)) = take_json_string(chunk) else {
            continue;
        };
        let Some(pos) = rest.find("\"action\":") else {
            continue;
        };
        let after = rest[pos + "\"action\":".len()..].trim_start();
        let Some((action, _)) = take_json_string(after) else {
            continue;
        };
        let verb = match action.as_str() {
            "close" => ViewAction::Close,
            "minimize" => ViewAction::Minimize,
            "fullscreen" => ViewAction::Fullscreen,
            _ => continue,
        };
        out.push((id, verb));
    }
    out
}

fn actions_for_page(line: &str, page_id: &str) -> Vec<ViewAction> {
    parse_actions_line(line)
        .into_iter()
        .filter(|(id, _)| id == page_id)
        .map(|(_, action)| action)
        .collect()
}

fn compositor_socket_path() -> Option<String> {
    if let Ok(explicit) = std::env::var("JAWNOS_COMPOSITOR_SOCKET") {
        if !explicit.trim().is_empty() {
            return Some(explicit.trim().to_string());
        }
    }
    if let Ok(runtime) = std::env::var("XDG_RUNTIME_DIR") {
        if !runtime.trim().is_empty() {
            return Some(format!("{}/jawnos-compositor.sock", runtime.trim()));
        }
    }
    None
}

fn compositor_request(socket: &str, command: &str) -> Option<String> {
    use std::io::{BufRead, BufReader, Write};
    use std::os::unix::net::UnixStream;
    use std::time::Duration;
    let mut stream = UnixStream::connect(socket).ok()?;
    let _ = stream.set_read_timeout(Some(Duration::from_millis(250)));
    let _ = stream.set_write_timeout(Some(Duration::from_millis(250)));
    stream.write_all(command.as_bytes()).ok()?;
    stream.write_all(b"\n").ok()?;
    let mut reader = BufReader::new(stream);
    let mut line = String::new();
    reader.read_line(&mut line).ok()?;
    Some(line)
}

fn rgb_to_frame(width: u32, height: u32, bytes: &[u8]) -> Option<jawn_ui::FrameBuffer> {
    let pixel_count = (width as usize).checked_mul(height as usize)?;
    if pixel_count == 0 || bytes.len() < pixel_count * 3 {
        return None;
    }
    let mut frame = jawn_ui::FrameBuffer::new(width, height);
    let mut pixels = Vec::with_capacity(pixel_count);
    for chunk in bytes.chunks_exact(3).take(pixel_count) {
        pixels.push(jawn_ui::Color {
            r: chunk[0],
            g: chunk[1],
            b: chunk[2],
            a: 255,
        });
    }
    if frame.copy_pixels(&pixels) {
        Some(frame)
    } else {
        None
    }
}

fn present_pixels(
    window: &mut DesktopWindow,
    pixels: &Option<(u32, u32, Vec<u8>)>,
) -> Result<(), String> {
    if let Some((width, height, bytes)) = pixels {
        if let Some(frame) = rgb_to_frame(*width, *height, bytes) {
            present_frame(window, &frame)?;
        }
    }
    Ok(())
}

fn present_pixels_changed(
    window: &mut DesktopWindow,
    pixels: &Option<(u32, u32, Vec<u8>)>,
    presented: &mut Option<(u32, u32, Vec<u8>)>,
) -> Result<(), String> {
    let Some((width, height, bytes)) = pixels else {
        return Ok(());
    };
    let unchanged = presented
        .as_ref()
        .map(|(last_width, last_height, last_bytes)| {
            *last_width == *width && *last_height == *height && last_bytes == bytes
        })
        .unwrap_or(false);
    if unchanged {
        return Ok(());
    }
    *presented = Some((*width, *height, bytes.clone()));
    present_pixels(window, pixels)
}

/// Whether a bound solo content view may run its page JavaScript pump.
///
/// A hidden, occluded, minimized or off-desk content view freezes its
/// timer/async/rAF pump: the compositor has unmapped the row, while the host
/// keeps the content process, bridge/transport, compositor list/page-actions
/// channel and Wayland event loop alive at the slow control poll so close,
/// minimize, fullscreen and show/resume still work. Legacy toplevel hosts are
/// not bound to a compositor row (`content_view == false`, `visible` stays
/// true) and keep pumping exactly as before.
fn content_view_js_pump_allowed(content_view: bool, visible: bool) -> bool {
    !content_view || visible
}

/// Whether the isolated untrusted host is bound to a compositor row: a
/// `--content-view` host with a page id, the same binding the first-party
/// content-view path uses. A bound hidden view freezes its JS pump and frames.
fn isolated_host_row_bound(content_view: bool, page_id: &str) -> bool {
    content_view && !page_id.is_empty()
}

/// Run an untrusted page in a sandboxed content process (A6) and present its
/// frames in a Wayland toplevel. The guest renders the page, the host routes
/// input, captures frames over IPC and restarts the guest after a crash. When
/// bound to a compositor row (`--content-view` + `--app-id`), a hidden,
/// occluded or minimized row freezes the guest JS pump and presentation while
/// the content process, health poll and page-actions channel stay alive.
fn run_isolated_host(
    title: &str,
    url: Option<&str>,
    html: &str,
    runtime: Option<&str>,
    width: u32,
    height: u32,
    seconds: Option<f32>,
    content_view: bool,
    content_app_id: &str,
    atspi: bool,
) -> Result<(), Box<dyn std::error::Error>> {
    let program = std::env::current_exe()?.to_string_lossy().to_string();
    let page_url = url.unwrap_or("https://localhost/");
    let mut host = jawn_web::WindowContentHost::open(
        1,
        page_url,
        html,
        program,
        runtime,
        width,
        height,
        unix_ms(),
    )?;
    // A9: when requested, publish this window on the session accessibility
    // bus (job 00001428). The bus thread serves AtspiHost; the host loop
    // refreshes the walker from the content process and drains screen-reader
    // requests into it.
    let atspi = atspi
        || std::env::var("JAWN_WEB_ATSPI")
            .map(|value| value == "1" || value.eq_ignore_ascii_case("true"))
            .unwrap_or(false);
    #[cfg(unix)]
    let atspi_host = if atspi {
        let walker = host
            .accessibility_walker()
            .unwrap_or(None)
            .unwrap_or_default();
        let service = jawn_web::AtspiHost::new(walker);
        let service_for_thread = service.clone();
        std::thread::spawn(move || {
            let (mut connection, bus_name) = match jawn_web::connect_atspi_bus() {
                Ok(connected) => connected,
                Err(error) => {
                    eprintln!("jawn-web: atspi bus connect failed: {error}");
                    return;
                }
            };
            let root = "/org/a11y/atspi/accessible/root";
            let plug = jawn_web::DbusValue::Struct(vec![
                jawn_web::DbusValue::Str(bus_name.clone()),
                jawn_web::DbusValue::ObjPath(root.to_string()),
            ]);
            if let Err(error) = connection.call(
                "org.a11y.atspi.Registry",
                root,
                "org.a11y.atspi.Socket",
                "Embed",
                "(so)",
                &[plug],
            ) {
                eprintln!("jawn-web: atspi embed failed: {error}");
                return;
            }
            eprintln!("jawn-web: atspi embedded bus={bus_name}");
            if let Err(error) =
                jawn_web::serve_host(&mut connection, &service_for_thread, &bus_name, 0)
            {
                eprintln!("jawn-web: atspi serve ended: {error}");
            }
        });
        Some(service)
    } else {
        None
    };
    #[cfg(not(unix))]
    let atspi_host: Option<jawn_web::AtspiHost> = {
        let _ = atspi;
        None
    };
    let content_page_id = content_view_page_id(content_app_id);
    let row_bound = isolated_host_row_bound(content_view, &content_page_id);
    let mut window = if row_bound {
        DesktopWindow::open_with_app_id(title, content_app_id, width, height)?
    } else {
        DesktopWindow::open(title, width, height)?
    };
    let _ = window.take_resize();
    let compositor_socket = if row_bound {
        compositor_socket_path()
    } else {
        None
    };
    let mut row_state = PageRowState::default();
    if row_bound {
        if let Some(socket) = compositor_socket.as_deref() {
            if let Some(line) = compositor_request(socket, "list") {
                row_state = page_row_state(&line, &content_page_id);
            }
        }
    }
    let mut hidden_by_action = false;
    let mut visible = row_state.visible && !hidden_by_action;
    let mut last_visible = visible;
    let mut pixels = host.capture().unwrap_or(None);
    let mut presented: Option<(u32, u32, Vec<u8>)> = None;
    if visible {
        present_pixels_changed(&mut window, &pixels, &mut presented)?;
    }
    let deadline = seconds.map(|s| Instant::now() + Duration::from_secs_f32(s.max(0.0)));
    let content_refresh = Duration::from_millis(500);
    let mut pump_log = LogThrottle::new(10_000);
    while window.is_running() {
        let mut force_present = false;
        if row_bound {
            if let Some(socket) = compositor_socket.as_deref() {
                if let Some(line) = compositor_request(socket, "list") {
                    row_state = page_row_state(&line, &content_page_id);
                }
                let command = if content_page_id.is_empty() {
                    "page-actions".to_string()
                } else {
                    format!("page-actions {}", content_page_id)
                };
                if let Some(line) = compositor_request(socket, &command) {
                    for action in actions_for_page(&line, &content_page_id) {
                        match action {
                            ViewAction::Close => {
                                host.shutdown();
                                return Ok(());
                            }
                            ViewAction::Minimize => {
                                hidden_by_action = !hidden_by_action;
                                force_present = !hidden_by_action;
                            }
                            ViewAction::Fullscreen => {
                                force_present = true;
                            }
                        }
                    }
                }
            }
        }
        visible = row_state.visible && !hidden_by_action;
        if visible != last_visible {
            if visible {
                force_present = true;
            }
            last_visible = visible;
        }
        let pump_js = content_view_js_pump_allowed(row_bound, visible);
        if force_present && visible {
            pixels = host.capture().unwrap_or(None);
            present_pixels_changed(&mut window, &pixels, &mut presented)?;
        }
        if let Some((new_width, new_height)) = window.take_resize() {
            if new_width > 0 && new_height > 0 {
                let _ = host.resize(new_width, new_height);
                if visible {
                    pixels = host.capture().unwrap_or(None);
                    present_pixels_changed(&mut window, &pixels, &mut presented)?;
                }
            }
        }
        let events = window.take_input();
        if !events.is_empty() && pump_js && visible {
            let mut forwarded = false;
            for event in &events {
                if host.send_input_event(event).is_ok() {
                    forwarded = true;
                }
            }
            if forwarded {
                pixels = host.capture().unwrap_or(None);
                present_pixels_changed(&mut window, &pixels, &mut presented)?;
            }
        }
        // Run due timers/async work in the guest; capture only when the page changed.
        // A hidden bound row freezes the guest pump (control/health stay alive).
        let mut next_wakeup = None;
        if pump_js {
            match host.pump() {
                Ok(pumped) => {
                    next_wakeup = pumped.next_wakeup_ms;
                    if pumped.changed && visible {
                        pixels = host.capture().unwrap_or(None);
                        present_pixels_changed(&mut window, &pixels, &mut presented)?;
                    }
                    if pumped.changed {
                        if let Some(service) = atspi_host.as_ref() {
                            if let Ok(Some(walker)) = host.accessibility_walker() {
                                service.refresh(walker);
                            }
                        }
                    }
                }
                Err(error) => {
                    let message = format!("jawn-web: content process pump: {error}");
                    if let Some(line) = pump_log.record(&message, unix_ms()) {
                        eprintln!("{line}");
                    }
                }
            }
        }
        if let Some(service) = atspi_host.as_ref() {
            while let Some(request) = service.take_request() {
                let (handle, action) = match request {
                    jawn_web::HostA11yRequest::Focus(handle) => {
                        (handle, jawn_web::AccessibilityAction::Focus)
                    }
                    jawn_web::HostA11yRequest::Activate(handle) => {
                        (handle, jawn_web::AccessibilityAction::Activate)
                    }
                };
                if let Ok(true) = host.send_accessibility_action(handle, action) {
                    if visible {
                        pixels = host.capture().unwrap_or(None);
                        present_pixels_changed(&mut window, &pixels, &mut presented)?;
                    }
                    if let Ok(Some(walker)) = host.accessibility_walker() {
                        service.refresh(walker);
                    }
                }
            }
        }
        match host.step(unix_ms()) {
            Ok(jawn_web::ContentHostStep::Crashed {
                reason,
                next_restart_ms,
            }) => {
                eprintln!(
                    "jawn-web: content process crashed ({reason}); next restart at {next_restart_ms:?}"
                );
            }
            Ok(jawn_web::ContentHostStep::Restarted) => {
                eprintln!("jawn-web: content process restarted");
                pixels = host.capture().unwrap_or(None);
                present_pixels_changed(&mut window, &pixels, &mut presented)?;
            }
            Ok(jawn_web::ContentHostStep::Healthy) => {}
            Err(error) => eprintln!("jawn-web: content process health: {error}"),
        }
        let timeout = match deadline {
            Some(deadline) => {
                let now = Instant::now();
                if now >= deadline {
                    break;
                }
                Some(deadline - now)
            }
            None => None,
        };
        // Event-driven child health: on Wayland a live content child provides an
        // exit fd the window wait blocks on, so an idle host sleeps until a
        // window event, guest timer, compositor refresh or child exit instead of
        // waking every 250ms to poll try_wait. The fixed health poll stays as the
        // fallback for X11, a crashed/backoff child (no fd) or no window backend.
        let child_fd = if window.supports_child_exit_fd() {
            host.child_exit_fd()
        } else {
            None
        };
        let exit_driven = child_fd.is_some();
        let wait_timeout = host_wait_timeout(
            timeout,
            unix_ms(),
            next_wakeup,
            row_bound,
            exit_driven,
            content_refresh,
        );
        window.poll_host(wait_timeout, child_fd)?;
    }
    host.shutdown();
    println!(
        "presented {}x{} page in {:?} (isolated, {} frames, {} restarts)",
        window.width(),
        window.height(),
        title,
        host.frames,
        host.restarts
    );
    Ok(())
}

/// Decide how long the isolated content-host loop waits in `window.poll*`.
///
/// `exit_driven` is true when a live content-child exit fd is part of the wait
/// (Wayland `poll_extra`), so the fixed 250ms health poll is unnecessary: child
/// exit wakes the wait directly. Guest timers, the compositor row refresh and an
/// explicit deadline still cap the sleep. Returns `None` to block until a window
/// event, guest timer, compositor poll or child exit.
fn host_wait_timeout(
    remaining: Option<Duration>,
    now_ms: u64,
    next_wakeup_ms: Option<u64>,
    row_bound: bool,
    exit_driven: bool,
    content_refresh: Duration,
) -> Option<Duration> {
    let mut timeout = remaining;
    if !exit_driven {
        let health_poll = Duration::from_millis(250);
        timeout = Some(timeout.map(|t| t.min(health_poll)).unwrap_or(health_poll));
    }
    if let Some(wakeup) = next_wakeup_ms {
        let wait = Duration::from_millis(wakeup.saturating_sub(now_ms).max(1));
        timeout = Some(timeout.map(|t| t.min(wait)).unwrap_or(wait));
    }
    if row_bound {
        timeout = Some(timeout.map(|t| t.min(content_refresh)).unwrap_or(content_refresh));
    }
    timeout
}

#[cfg(test)]
mod host_wait_timeout_tests {
    use super::host_wait_timeout;
    use std::time::Duration;

    const NOW_MS: u64 = 1_000_000;
    const REFRESH: Duration = Duration::from_millis(500);

    #[test]
    fn idle_running_child_with_exit_fd_blocks_without_health_poll() {
        // Wayland, live child, no timers/deadline/compositor row: block until the
        // window fd or child exit; the 250ms health wakeup is gone.
        let timeout = host_wait_timeout(None, NOW_MS, None, false, true, REFRESH);
        assert_eq!(timeout, None);
    }

    #[test]
    fn idle_without_exit_fd_keeps_the_250ms_health_poll() {
        // X11, no live child (crashed/backoff) or no extra-fd wait: legacy cap.
        let timeout = host_wait_timeout(None, NOW_MS, None, false, false, REFRESH);
        assert_eq!(timeout, Some(Duration::from_millis(250)));
    }

    #[test]
    fn guest_timer_caps_an_otherwise_infinite_exit_driven_wait() {
        let wake = NOW_MS + 1000;
        let timeout = host_wait_timeout(None, NOW_MS, Some(wake), false, true, REFRESH);
        assert_eq!(timeout, Some(Duration::from_millis(1000)));
    }

    #[test]
    fn guest_timer_cannot_lengthen_the_health_fallback() {
        let wake = NOW_MS + 5000;
        let timeout = host_wait_timeout(None, NOW_MS, Some(wake), false, false, REFRESH);
        assert_eq!(timeout, Some(Duration::from_millis(250)));
    }

    #[test]
    fn compositor_row_refresh_caps_exit_driven_wait() {
        // A bound compositor row keeps its 500ms control poll even with a child fd.
        let timeout = host_wait_timeout(None, NOW_MS, None, true, true, REFRESH);
        assert_eq!(timeout, Some(Duration::from_millis(500)));
    }

    #[test]
    fn deadline_remaining_caps_both_modes() {
        assert_eq!(
            host_wait_timeout(Some(Duration::from_millis(100)), NOW_MS, None, false, true, REFRESH),
            Some(Duration::from_millis(100))
        );
        // Fallback health poll is shorter than a far deadline.
        assert_eq!(
            host_wait_timeout(
                Some(Duration::from_millis(5000)),
                NOW_MS,
                None,
                false,
                false,
                REFRESH
            ),
            Some(Duration::from_millis(250))
        );
    }

    #[test]
    fn nearest_of_timer_and_refresh_wins() {
        // Guest wakeup in 100ms beats the 500ms compositor refresh, exit-driven.
        let wake = NOW_MS + 100;
        let timeout = host_wait_timeout(None, NOW_MS, Some(wake), true, true, REFRESH);
        assert_eq!(timeout, Some(Duration::from_millis(100)));
    }
}

/// Run the live first-party host with page JS on a dedicated page worker
/// thread: this thread only polls the window, forwards input and presents
/// frames (job 00000947).
#[allow(clippy::too_many_arguments)]
fn run_page_worker_host(
    title: &str,
    url: &str,
    html: &str,
    runtime_name: &str,
    route_bridge: bool,
    width: u32,
    height: u32,
    seconds: Option<f32>,
    content_view: bool,
    content_app_id: &str,
    window_id: &str,
) -> Result<(), Box<dyn std::error::Error>> {
    let window_identity = host_window_identity(content_view, content_app_id, window_id);
    let mut window = if !window_identity.is_empty() {
        DesktopWindow::open_with_app_id(title, &window_identity, width, height)?
    } else {
        DesktopWindow::open(title, width, height)?
    };
    let _ = window.take_resize();
    let compositor_socket = if content_view {
        compositor_socket_path()
    } else {
        None
    };
    let content_page_id = content_view_page_id(content_app_id);
    let mut row_state = PageRowState::default();
    if content_view {
        if let Some(socket) = compositor_socket.as_deref() {
            if let Some(line) = compositor_request(socket, "list") {
                row_state = page_row_state(&line, &content_page_id);
            }
        }
    }
    let mut hidden_by_action = false;
    let mut visible = row_state.visible && !hidden_by_action;
    let mut last_visible = visible;
    let trace = std::env::var("JAWN_WEB_TRACE")
        .map(|value| value != "0" && !value.is_empty())
        .unwrap_or(false);
    let trace_slow_ms = std::env::var("JAWN_WEB_TRACE_SLOW_MS")
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(20);
    let click_at = std::env::var("JAWN_WEB_CLICK_AT").ok().and_then(|value| {
        let (x, y) = value.split_once(',')?;
        Some((x.trim().parse().ok()?, y.trim().parse().ok()?))
    });
    let click_selector = std::env::var("JAWN_WEB_CLICK_SELECTOR")
        .ok()
        .filter(|value| !value.is_empty());
    let click_after_ms: u64 = std::env::var("JAWN_WEB_CLICK_MS")
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(2000);
    let click_every_ms: Option<u64> = std::env::var("JAWN_WEB_CLICK_EVERY_MS")
        .ok()
        .and_then(|value| value.parse().ok());
    let click_move_ms: u64 = std::env::var("JAWN_WEB_CLICK_MOVE_MS")
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(120);
    let mut config = jawn_web::PageWorkerConfig::new(
        html.to_string(),
        url.to_string(),
        runtime_name.to_string(),
        true,
        route_bridge,
        width,
        height,
    );
    config.now_ms = unix_ms();
    config.trace = trace;
    config.trace_slow_ms = trace_slow_ms;
    // Synthetic clicks are injected from the host thread below, through the
    // same send_input path a real click takes (job 00000968 preemption).
    let mut worker = jawn_web::PageWorker::spawn(config);
    worker.set_visible(visible);
    if window.width() != width || window.height() != height {
        worker.resize(window.width(), window.height());
    }
    if let Err(error) = worker.wait_ready(Duration::from_secs(60)) {
        eprintln!("jawn-web: {error}");
        worker.shutdown();
        return Err(error.into());
    }
    let mut last_cursor = jawn_ui::Cursor::Auto;
    let content_refresh = Duration::from_millis(500);
    let click_stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let result: Result<(), Box<dyn std::error::Error>> = std::thread::scope(|scope| {
        if click_at.is_some() || click_selector.is_some() {
            let worker_ref = &worker;
            let stop = std::sync::Arc::clone(&click_stop);
            let selector = click_selector.clone();
            scope.spawn(move || {
                let point = |worker_ref: &jawn_web::PageWorker| -> Option<(i32, i32)> {
                    if let Some((x, y)) = click_at {
                        return Some((x, y));
                    }
                    if let Some(selector) = selector.as_deref() {
                        let expr = format!(
                            "(function(){{var e=document.querySelector({}); if(!e) return 'none'; var r=e.getBoundingClientRect(); return r.left+','+r.top+','+r.width+','+r.height;}})()",
                            format!("{selector:?}")
                        );
                        match worker_ref.eval(&expr, Duration::from_secs(2)) {
                            Ok(text) => {
                                let parts: Vec<f64> = text
                                    .split(',')
                                    .filter_map(|part| part.trim().parse::<f64>().ok())
                                    .collect();
                                if parts.len() == 4 && parts[2] > 0.0 && parts[3] > 0.0 {
                                    return Some((
                                        (parts[0] + parts[2] / 2.0).round() as i32,
                                        (parts[1] + parts[3] / 2.0).round() as i32,
                                    ));
                                }
                            }
                            Err(error) => {
                                if trace {
                                    eprintln!("jawn-web trace: click selector eval: {error}");
                                }
                            }
                        }
                    }
                    None
                };
                let start = Instant::now();
                let sleep_until = |at_ms: u64| -> bool {
                    loop {
                        if stop.load(std::sync::atomic::Ordering::SeqCst) {
                            return false;
                        }
                        let elapsed = start.elapsed().as_millis() as u64;
                        if elapsed >= at_ms {
                            return true;
                        }
                        let remain = (at_ms - elapsed).min(50).max(1);
                        std::thread::sleep(Duration::from_millis(remain));
                    }
                };
                let mut scheduled = click_after_ms;
                loop {
                    let move_at = scheduled.saturating_sub(click_move_ms);
                    if click_move_ms > 0 && move_at > 0 {
                        if !sleep_until(move_at) {
                            break;
                        }
                        if let Some((cx, cy)) = point(worker_ref) {
                            worker_ref.send_input(jawn_ui::InputEvent::PointerMove { x: cx, y: cy });
                            if trace {
                                eprintln!("jawn-web trace: injected move at {cx},{cy}");
                            }
                        }
                    }
                    if !sleep_until(scheduled) {
                        break;
                    }
                    if let Some((cx, cy)) = point(worker_ref) {
                        worker_ref.send_input(jawn_ui::InputEvent::PointerButton {
                            x: cx,
                            y: cy,
                            button: jawn_ui::PointerButton::Left,
                            pressed: true,
                        });
                        worker_ref.send_input(jawn_ui::InputEvent::PointerButton {
                            x: cx,
                            y: cy,
                            button: jawn_ui::PointerButton::Left,
                            pressed: false,
                        });
                        if trace {
                            eprintln!(
                                "jawn-web trace: injected click at {cx},{cy} (scheduled {scheduled}ms)"
                            );
                        }
                    }
                    match click_every_ms {
                        Some(every) if every > 0 => scheduled += every,
                        _ => break,
                    }
                }
            });
        }
        let deadline = seconds.map(|s| Instant::now() + Duration::from_secs_f32(s.max(0.0)));
        while window.is_running() {
        if content_view {
            if let Some(socket) = compositor_socket.as_deref() {
                if let Some(line) = compositor_request(socket, "list") {
                    row_state = page_row_state(&line, &content_page_id);
                }
                let command = if content_page_id.is_empty() {
                    "page-actions".to_string()
                } else {
                    format!("page-actions {}", content_page_id)
                };
                if let Some(line) = compositor_request(socket, &command) {
                    for action in actions_for_page(&line, &content_page_id) {
                        match action {
                            ViewAction::Close => {
                                return Ok(());
                            }
                            ViewAction::Minimize => {
                                hidden_by_action = !hidden_by_action;
                            }
                            ViewAction::Fullscreen => {}
                        }
                    }
                }
            }
        }
        visible = row_state.visible && !hidden_by_action;
        if visible != last_visible {
            worker.set_visible(visible);
            last_visible = visible;
        }
        if let Some((new_width, new_height)) = window.take_resize() {
            if new_width > 0 && new_height > 0 {
                worker.resize(new_width, new_height);
            }
        }
        for event in window.take_input() {
            worker.send_input(event);
        }
        while let Some(frame) = worker.take_frame() {
            if visible && frame.width() == window.width() && frame.height() == window.height() {
                present_frame(&mut window, &frame)?;
            }
        }
        if let Some(cursor) = worker.take_cursor() {
            if cursor != last_cursor {
                let _ = window.set_cursor(cursor);
                last_cursor = cursor;
            }
        }
        if let Some(error) = worker.take_error() {
            eprintln!("jawn-web: page worker: {error}");
            return Err(error.into());
        }
        let mut timeout = match deadline {
            Some(deadline) => {
                let now = Instant::now();
                if now >= deadline {
                    break;
                }
                Some(deadline - now)
            }
            None => None,
        };
        if content_view {
            timeout = Some(timeout.map(|t| t.min(content_refresh)).unwrap_or(content_refresh));
        }
        // On Wayland the worker wakes the host through the wake pipe when it
        // publishes a frame/state, so the host blocks until input or a frame
        // (no 1 ms spin on the worker's immediate rAF deadline). Backends with
        // no extra-fd wait (X11) poll while the worker is active.
        if !window.supports_child_exit_fd()
            && (worker.next_wakeup_ms().is_some() || worker.audio_running())
        {
            let wait = Duration::from_millis(16);
            timeout = Some(timeout.map(|t| t.min(wait)).unwrap_or(wait));
        }
        window.poll_host(timeout, worker.wake_fd())?;
        worker.drain_wake();
    }
    Ok(())
    });
    click_stop.store(true, std::sync::atomic::Ordering::SeqCst);
    result?;
    worker.shutdown();
    println!("presented {}x{} page in {:?}", window.width(), window.height(), title);
    Ok(())
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let raw_args: Vec<String> = std::env::args().skip(1).collect();
    if raw_args.iter().any(|arg| arg == jawn_web::CONTENT_PROCESS_FLAG) {
        let config = match jawn_web::parse_content_process_args(&raw_args) {
            Ok(Some(config)) => config,
            Ok(None) => unreachable!("the content-process flag was present"),
            Err(error) => {
                eprintln!("jawn-web: {error}");
                std::process::exit(2);
            }
        };
        if !config.ipc_stdio {
            eprintln!("jawn-web: content-process mode expects --ipc-stdio");
            std::process::exit(2);
        }
        if let Err(error) = config.enforce_sandbox() {
            eprintln!("jawn-web: sandbox enforcement: {error}");
            std::process::exit(2);
        }
        return match jawn_web::run_content_process_stdio(&config) {
            Ok(jawn_web::ContentProcessOutcome::Shutdown(reason)) => {
                eprintln!("jawn-web: content process shutdown: {reason}");
                Ok(())
            }
            Ok(jawn_web::ContentProcessOutcome::Closed) => Ok(()),
            Ok(jawn_web::ContentProcessOutcome::Crash(reason)) => {
                eprintln!("jawn-web: content process crash: {reason}");
                std::process::exit(1);
            }
            Err(error) => {
                eprintln!("jawn-web: content process IPC error: {error}");
                std::process::exit(1);
            }
        };
    }
    let mut mode = String::from("host");
    let mut seen_mode = false;
    let mut width: u32 = 480;
    let mut height: u32 = 160;
    let mut out: Option<String> = None;
    let mut seconds: Option<f32> = None;
    let mut title = String::from("jawn-web");
    let mut file: Option<String> = None;
    let mut runtime_name: Option<String> = None;
    let mut capabilities = false;
    let mut url_arg: Option<String> = None;
    let mut first_party = false;
    let mut route_bridge = false;
    let mut content_view = false;
    let mut content_app_id_arg: Option<String> = None;
    let mut window_id_arg: Option<String> = None;
    let mut rect_size: Option<(u32, u32)> = None;
    let mut settle_ms: Option<u64> = None;
    let mut atspi = false;

    let mut args = raw_args.into_iter();
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "render" | "host" if !seen_mode => {
                mode = arg;
                seen_mode = true;
            }
            "--width" => {
                let value = args.next().ok_or("--width wants a number")?;
                width = parse_dim("--width", &value);
            }
            "--height" => {
                let value = args.next().ok_or("--height wants a number")?;
                height = parse_dim("--height", &value);
            }
            "--out" => {
                out = Some(args.next().ok_or("--out wants a path")?);
            }
            "--seconds" => {
                let value = args.next().ok_or("--seconds wants a number")?;
                seconds = Some(value.parse().map_err(|_| "--seconds wants a number")?);
            }
            "--settle-ms" => {
                let value = args.next().ok_or("--settle-ms wants milliseconds")?;
                settle_ms = Some(
                    value
                        .parse()
                        .map_err(|_| "--settle-ms wants milliseconds")?,
                );
            }
            "--title" => {
                title = args.next().ok_or("--title wants text")?;
            }
            "--runtime" => {
                runtime_name = Some(args.next().ok_or("--runtime wants a name")?);
            }
            "--url" => {
                url_arg = Some(args.next().ok_or("--url wants a URL")?);
            }
            "--first-party" | "--trusted" => {
                first_party = true;
            }
            "--route-bridge" => {
                route_bridge = true;
            }
            "--content-view" | "--view" => {
                content_view = true;
            }
            "--window-id" | "--app-identity" => {
                window_id_arg = Some(args.next().ok_or("--window-id wants an id")?);
            }
            "--app-id" | "--page-window" => {
                let value = args.next().ok_or("--app-id wants an id")?;
                content_app_id_arg = Some(value);
                content_view = true;
            }
            "--rect" => {
                let value = args.next().ok_or("--rect wants X,Y,W,H")?;
                rect_size = Some(parse_rect(&value));
            }
            "--atspi" => {
                atspi = true;
            }
            "--capabilities" => {
                capabilities = true;
            }
            "-h" | "--help" => {
                usage();
                return Ok(());
            }
            other if other.starts_with('-') && other != "-" => {
                eprintln!("jawn-web: unknown option: {other}");
                usage();
                std::process::exit(2);
            }
            other => {
                if file.is_some() {
                    eprintln!("jawn-web: only one input file is accepted");
                    std::process::exit(2);
                }
                file = Some(other.to_string());
            }
        }
    }

    if capabilities {
        println!("{}", jawn_web::runtime_capabilities_json());
        return Ok(());
    }

    let content_app_id = content_app_id_arg
        .as_deref()
        .map(content_view_app_id)
        .unwrap_or_default();
    if content_view && content_app_id.is_empty() {
        eprintln!("jawn-web: --content-view wants --app-id ID or --page-window ID");
        std::process::exit(2);
    }
    let content_page_id = content_view_page_id(&content_app_id);
    if let Some((rect_width, rect_height)) = rect_size {
        width = rect_width;
        height = rect_height;
    }

    // Select and construct the requested JS backend, degrading with a clean
    // message and exit code 2 instead of panicking on an unavailable name.
    let mut js_runtime: Option<Box<dyn jawn_web::JsRuntime>> = match runtime_name.as_deref() {
        Some(name) => match jawn_web::select_runtime(Some(name)) {
            Ok(runtime) => {
                eprintln!("jawn-web: JS runtime {} ready", runtime.name());
                Some(runtime)
            }
            Err(error) => {
                eprintln!("jawn-web: {error}");
                std::process::exit(2);
            }
        },
        None => None,
    };

    let html = read_html(file.as_deref())?;
    // The live first-party Manager view runs page JS on a dedicated page
    // worker thread so window input and frame presentation never wait on the
    // pump (job 00000947). `JAWN_WEB_INPROCESS=1` keeps the old in-thread loop.
    let scriptable_runtime = js_runtime
        .as_ref()
        .map(|runtime| runtime.name() != "none")
        .unwrap_or(false);
    let worker_host = mode == "host"
        && first_party
        && scriptable_runtime
        && url_arg.is_some()
        && std::env::var("JAWN_WEB_INPROCESS")
            .map(|value| value.is_empty() || value == "0")
            .unwrap_or(true);
    if worker_host {
        drop(js_runtime);
        return run_page_worker_host(
            &title,
            url_arg.as_deref().unwrap_or(""),
            &html,
            runtime_name.as_deref().unwrap_or("jawnjs"),
            route_bridge,
            width,
            height,
            seconds,
            content_view,
            &content_app_id,
            window_id_arg.as_deref().unwrap_or(""),
        );
    }
    // Untrusted content never renders in the host process: `host` mode runs it
    // in a sandboxed content process (A6) with live crash recovery and page
    // scripts executed inside the guest. First-party Manager views keep the
    // in-process script path for now.
    if mode == "host" && !first_party {
        return run_isolated_host(
            &title,
            url_arg.as_deref(),
            &html,
            runtime_name.as_deref(),
            width,
            height,
            seconds,
            content_view,
            &content_app_id,
            atspi,
        );
    }
    let mut page = jawn_web::Page::parse(&html);
    // The viewport is what window.innerWidth/innerHeight and the layout APIs read
    // while page scripts run; set it before run_page so a Manager page sizes its
    // canvases and taskbar to the real window (job 00000447).
    page.set_viewport(width as i32, height as i32);
    // Relative image URLs (`/icons/sets/...`) resolve against the page origin
    // even for a static render with no script runtime.
    if let Some(url) = url_arg.as_deref() {
        page.set_page_url(url);
    }
    // The standalone host supplies the wire transport: plain HTTP over TCP by
    // default, or native-tls when that feature is compiled. The library default
    // is OfflineTransport until a host installs one.
    #[cfg(feature = "native-tls")]
    page.network
        .set_transport(Box::new(jawn_web::NativeTlsTransport::default()));
    #[cfg(not(feature = "native-tls"))]
    page.network
        .set_transport(Box::new(jawn_web::TcpTransport::default()));

    // Run page scripts once under the house trust policy. A `none`/missing
    // backend or a missing origin leaves the viewer static (render/host still
    // work); only an explicit, scriptable runtime + URL executes page JS.
    let scriptable = js_runtime
        .as_ref()
        .map(|runtime| runtime.name() != "none")
        .unwrap_or(false);
    // The page's WebAudio graph plays to a real device through a player child
    // (`JAWN_AUDIO_SINK`, else the first pw-cat/pacat/aplay on PATH); attach it
    // before `run_page` so a page's load-time `new AudioContext()` starts output,
    // and the host loop pumps 20 ms blocks while output is running
    // (job 00000513 fix 4, job 00000530).
    if scriptable {
        if let Some(command) = jawn_web::device_sink_command() {
            match jawn_web::CommandAudioSink::new(command) {
                Ok(sink) => {
                    eprintln!("jawn-web: audio output: {}", sink.label());
                    page.audio.attach_device_sink(sink);
                }
                Err(error) => eprintln!("jawn-web: audio output: cannot start the sink: {error}"),
            }
        }
    }
    if scriptable {
        if let Some(url) = url_arg.as_deref() {
            let policy = jawn_web::host_page_policy(first_party);
            let now_ms = unix_ms();

            if route_bridge {
                if !first_party {
                    eprintln!("jawn-web: --route-bridge is refused for untrusted content; pass --first-party for a Manager page");
                    std::process::exit(2);
                }
                let rt = js_runtime.as_mut().expect("scriptable runtime present");
                let transport = match jawn_web::LineRouteTransport::spawn_default() {
                    Ok(transport) => transport,
                    Err(error) => {
                        eprintln!("jawn-web: route bridge transport: {error}");
                        std::process::exit(2);
                    }
                };
                if let Err(error) =
                    page.install_route_bridge_with_policy(&mut **rt, &policy, transport)
                {
                    eprintln!("jawn-web: {error}");
                    std::process::exit(2);
                }
            }

            let rt = js_runtime.as_mut().expect("scriptable runtime present");
            match page.run_page(url, &mut **rt, &policy, now_ms) {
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
                            failure.phase, failure.location(), failure.message
                        );
                    }
                }
                Err(error) => eprintln!("jawn-web: page run error: {error}"),
            }
        } else {
            eprintln!("jawn-web: --runtime selected but no --url; rendering statically (pass --url to run page scripts)");
        }
    }

    if mode == "render" {
        if let Some(rt) = js_runtime.as_deref() {
            print_stats(rt, "load");
        }
        // `--settle-ms` pumps due timers, animation frames, XHR/WebSocket and
        // dynamic assets before the snapshot, so a page whose layout is built
        // asynchronously (the Manager sizes its background canvases after
        // load) is captured in its settled state rather than at first paint
        // (job 00000447).
        if let Some(ms) = settle_ms {
            if scriptable {
                if let (Some(url), Some(rt)) = (url_arg.as_deref(), js_runtime.as_mut()) {
                    let settle_policy = jawn_web::host_page_policy(first_party);
                    let end = Instant::now() + Duration::from_millis(ms);
                    let mut settle_log = LogThrottle::new(10_000);
                    // A single pump can outlast the whole settle window: the
                    // first turn runs every timer that fell due while the page
                    // loaded (and fetching the page's queued XHRs can itself
                    // take seconds), while their replies are only delivered on
                    // later turns (job 00000483). Once the deadline passes,
                    // keep pumping while XHRs are pending so those replies
                    // land before the snapshot, bounded by pump count so a
                    // persistent socket or long poll cannot hang render.
                    let mut pumps = 0u32;
                    let mut drain_limit: Option<u32> = None;
                    loop {
                        let now_ms = unix_ms();
                        if let Err(error) =
                            page.pump_async_at(&mut **rt, 1 << 22, now_ms)
                        {
                            let message = format!("jawn-web: settle pump: {error}");
                            if let Some(line) = settle_log.record(&message, now_ms) {
                                eprintln!("{line}");
                            }
                        }
                        let _ = page.pump_dynamic_assets(
                            &mut **rt,
                            url,
                            &settle_policy.scripts,
                            now_ms,
                        );
                        let invalidation = page.take_invalidation();
                        if invalidation.style {
                            page.refresh_styles();
                        }
                        pumps += 1;
                        let now = Instant::now();
                        if now >= end {
                            // Past the window: give the in-flight XHRs two more
                            // pumps (one fetches the queued batch, the next
                            // delivers their bodies and fires the handlers) and
                            // stop, so the page's own polling timers and open
                            // socket cannot keep render pumping forever.
                            let limit = *drain_limit.get_or_insert(pumps + 2);
                            if !page.has_pending_xhr() || pumps >= limit {
                                break;
                            }
                            continue;
                        }
                        let remain = end.saturating_duration_since(now);
                        let wait = match page.next_wakeup_ms() {
                            Some(wake) => Duration::from_millis(wake.saturating_sub(unix_ms())),
                            None => Duration::from_millis(50),
                        };
                        std::thread::sleep(wait.min(remain).min(Duration::from_millis(50)));
                    }
                }
            }
        }
        let frame = page.frame(width as i32, height as i32);
        if let Some(rt) = js_runtime.as_deref() {
            print_stats(rt, "settle");
        }
        let bytes = ppm(&frame);
        match out {
            Some(path) => std::fs::write(path, bytes)?,
            None => io::stdout().write_all(&bytes)?,
        }
        return Ok(());
    }

    let window_identity = host_window_identity(
        content_view,
        &content_app_id,
        window_id_arg.as_deref().unwrap_or(""),
    );
    let mut window = if !window_identity.is_empty() {
        DesktopWindow::open_with_app_id(&title, &window_identity, width, height)?
    } else {
        DesktopWindow::open(&title, width, height)?
    };
    let _ = window.take_resize();
    let compositor_socket = if content_view {
        compositor_socket_path()
    } else {
        None
    };
    let mut row_state = PageRowState::default();
    if content_view {
        if let Some(socket) = compositor_socket.as_deref() {
            if let Some(line) = compositor_request(socket, "list") {
                row_state = page_row_state(&line, &content_page_id);
            }
        }
    }
    let mut hidden_by_action = false;
    let mut visible = row_state.visible && !hidden_by_action;
    let mut last_visible = visible;
    let mut retained = jawn_web::SceneCache::new();
    let mut frame = FrameBuffer::new(window.width(), window.height());
    let mut last_cursor = jawn_ui::Cursor::Auto;
    let mut pointer_at: Option<(i32, i32)> = None;
    retained.paint_frame(
        &mut page,
        window.width() as i32,
        window.height() as i32,
        &mut frame,
    );
    let _ = page.take_invalidation();
    if visible {
        present_frame(&mut window, &frame)?;
    }
    let deadline = seconds.map(|s| Instant::now() + Duration::from_secs_f32(s.max(0.0)));
    let content_refresh = Duration::from_millis(500);
    let host_policy = jawn_web::host_page_policy(first_party);
    let mut pump_log = LogThrottle::new(10_000);
    // Job 00000946 click-stall profiling: `JAWN_WEB_TRACE=1` logs every input
    // event's dispatch/style/paint/present times and every pump turn slower
    // than `JAWN_WEB_TRACE_SLOW_MS` (default 20 ms) with its per-phase
    // breakdown. `JAWN_WEB_CLICK_AT=X,Y` (with `JAWN_WEB_CLICK_MS`, default
    // 2000) injects one synthetic left click so a page can be measured with no
    // physical input.
    let trace = std::env::var("JAWN_WEB_TRACE")
        .map(|value| value != "0" && !value.is_empty())
        .unwrap_or(false);
    let trace_slow_ms: u64 = std::env::var("JAWN_WEB_TRACE_SLOW_MS")
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(20);
    let click_at: Option<(i32, i32)> = std::env::var("JAWN_WEB_CLICK_AT").ok().and_then(|value| {
        let (x, y) = value.split_once(',')?;
        Some((x.trim().parse().ok()?, y.trim().parse().ok()?))
    });
    let click_after_ms: u64 = std::env::var("JAWN_WEB_CLICK_MS")
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(2000);
    let click_selector: Option<String> = std::env::var("JAWN_WEB_CLICK_SELECTOR")
        .ok()
        .filter(|value| !value.is_empty());
    let click_every_ms: Option<u64> = std::env::var("JAWN_WEB_CLICK_EVERY_MS")
        .ok()
        .and_then(|value| value.parse().ok());
    let loop_start = Instant::now();
    let mut click_scheduled_ms = click_after_ms;
    let mut clicks_injected = 0u64;
    let mut last_poll_return: Option<Instant> = None;
    let mut trace_turns = 0u64;
    if trace {
        if let Some(rt) = js_runtime.as_mut() {
            let _ = rt.eval("globalThis.__jawn_trace_callbacks = true;");
        }
    }
    while window.is_running() {
        let mut force_present = false;
        if content_view {
            if let Some(socket) = compositor_socket.as_deref() {
                if let Some(line) = compositor_request(socket, "list") {
                    row_state = page_row_state(&line, &content_page_id);
                }
                let command = if content_page_id.is_empty() {
                    "page-actions".to_string()
                } else {
                    format!("page-actions {}", content_page_id)
                };
                if let Some(line) = compositor_request(socket, &command) {
                    for action in actions_for_page(&line, &content_page_id) {
                        match action {
                            ViewAction::Close => return Ok(()),
                            ViewAction::Minimize => {
                                hidden_by_action = !hidden_by_action;
                                force_present = !hidden_by_action;
                            }
                            ViewAction::Fullscreen => {
                                force_present = true;
                            }
                        }
                    }
                }
            }
        }
        visible = row_state.visible && !hidden_by_action;
        if visible != last_visible {
            if visible {
                force_present = true;
            }
            last_visible = visible;
        }
        if force_present && visible {
            let (w, h) = (window.width() as i32, window.height() as i32);
            let invalidation = page.take_invalidation();
            if invalidation.style {
                page.refresh_styles();
            }
            retained.paint_frame(&mut page, w, h, &mut frame);
            present_frame(&mut window, &frame)?;
        }
        if let Some((new_width, new_height)) = window.take_resize() {
            if new_width > 0 && new_height > 0 {
                let invalidation = page.take_invalidation();
                if invalidation.style {
                    page.refresh_styles();
                }
                retained.paint_frame(&mut page, new_width as i32, new_height as i32, &mut frame);
                if visible {
                    present_frame(&mut window, &frame)?;
                }
            }
        }
        let mut events = window.take_input();
        let click_due = (click_at.is_some() || click_selector.is_some())
            && loop_start.elapsed().as_millis() as u64 >= click_scheduled_ms;
        if click_due {
            let mut point = click_at;
            if let Some(selector) = click_selector.as_deref() {
                point = None;
                if !scriptable {
                    if trace {
                        eprintln!("jawn-web trace: click selector {selector} needs a scriptable runtime");
                    }
                } else if let Some(rt) = js_runtime.as_mut() {
                    let expr = format!(
                        "(function(){{var e=document.querySelector({}); if(!e) return 'none'; var r=e.getBoundingClientRect(); return r.left+','+r.top+','+r.width+','+r.height;}})()",
                        format!("{selector:?}")
                    );
                    match page.eval_with_dom(&mut **rt, &expr) {
                        Ok(jawn_web::JsValue::String(text)) => {
                            let parts: Vec<f64> = text
                                .split(',')
                                .filter_map(|part| part.trim().parse::<f64>().ok())
                                .collect();
                            if parts.len() == 4 && parts[2] > 0.0 && parts[3] > 0.0 {
                                point = Some((
                                    (parts[0] + parts[2] / 2.0).round() as i32,
                                    (parts[1] + parts[3] / 2.0).round() as i32,
                                ));
                            } else if trace {
                                eprintln!("jawn-web trace: click selector {selector} -> {text:?}");
                            }
                        }
                        other => {
                            if trace {
                                eprintln!("jawn-web trace: click selector {selector} eval -> {other:?}");
                            }
                        }
                    }
                }
            }
            if let Some((cx, cy)) = point {
                events.push(jawn_ui::InputEvent::PointerButton {
                    x: cx,
                    y: cy,
                    button: jawn_ui::PointerButton::Left,
                    pressed: true,
                });
                events.push(jawn_ui::InputEvent::PointerButton {
                    x: cx,
                    y: cy,
                    button: jawn_ui::PointerButton::Left,
                    pressed: false,
                });
                clicks_injected += 1;
                if trace {
                    eprintln!(
                        "jawn-web trace: injected click #{} at {cx},{cy} (scheduled {click_scheduled_ms}ms)",
                        clicks_injected
                    );
                }
                let now_ms = loop_start.elapsed().as_millis() as u64;
                click_scheduled_ms = match click_every_ms {
                    Some(every) if every > 0 => now_ms + every,
                    _ => u64::MAX,
                };
            } else {
                click_scheduled_ms = loop_start.elapsed().as_millis() as u64 + 200;
            }
        }
        if !events.is_empty() && visible {
            let input_start = Instant::now();
            let since_poll_ms = last_poll_return
                .map(|at| input_start.duration_since(at).as_millis() as u64)
                .unwrap_or(0);
            let layout_start = Instant::now();
            let (w, h) = (window.width() as i32, window.height() as i32);
            let (document, boxes) = page.input_snapshot(w, h);
            let layout_us = layout_start.elapsed().as_micros() as u64;
            let dispatch_start = Instant::now();
            let mut handled = false;
            for event in &events {
                match event {
                    jawn_ui::InputEvent::PointerMove { x, y }
                    | jawn_ui::InputEvent::PointerButton { x, y, .. } => {
                        pointer_at = Some((*x, *y));
                    }
                    _ => {}
                }
                if scriptable {
                    if let Some(rt) = js_runtime.as_mut() {
                        handled |= page.handle_input_to_js(&mut **rt, boxes.as_slice(), event);
                    }
                } else {
                    handled |= page.dom.handle_input(boxes.as_slice(), event);
                }
            }
            let dispatch_us = dispatch_start.elapsed().as_micros() as u64;
            if let Some((px, py)) = pointer_at {
                let cursor = page.cursor_at(document.as_ref(), boxes.as_slice(), w, h, px, py);
                if cursor != last_cursor {
                    let _ = window.set_cursor(cursor);
                    last_cursor = cursor;
                }
            }
            let mut style_us = 0u64;
            let mut paint_us = 0u64;
            let mut present_us = 0u64;
            if handled || page.is_dirty() {
                let invalidation = page.take_invalidation();
                let style_start = Instant::now();
                if invalidation.style {
                    page.refresh_styles();
                }
                style_us = style_start.elapsed().as_micros() as u64;
                let paint_start = Instant::now();
                retained.paint_frame(&mut page, w, h, &mut frame);
                paint_us = paint_start.elapsed().as_micros() as u64;
                let present_start = Instant::now();
                let _ = present_frame(&mut window, &frame);
                present_us = present_start.elapsed().as_micros() as u64;
            }
            if trace {
                eprintln!(
                    "jawn-web trace: input events={} since_poll_ms={} layout_us={} dispatch_us={} style_us={} paint_us={} present_us={} total_us={}",
                    events.len(),
                    since_poll_ms,
                    layout_us,
                    dispatch_us,
                    style_us,
                    paint_us,
                    present_us,
                    input_start.elapsed().as_micros() as u64
                );
            }
        }

        let mut timeout = match deadline {
            Some(deadline) => {
                let now = Instant::now();
                if now >= deadline {
                    break;
                }
                Some(deadline - now)
            }
            None => None,
        };

        // Bound solo content views freeze their JS timer/async/rAF pump while
        // the compositor hides, occludes or minimizes the row; the control
        // plane (list + page-actions poll, Wayland events, process/transport)
        // stays alive at the slow content_refresh poll. Legacy/demo toplevels
        // are not row-bound and always pump (visible stays true for them).
        let pump_js = content_view_js_pump_allowed(content_view, visible);

        // Sleep to the next timer/rAF/XHR wakeup; None means the page is idle
        // and the host blocks on input with zero timed frames. A frozen hidden
        // view has no JS timers to service, so it keeps the slow control poll
        // (content_refresh) rather than a page-timer deadline.
        if scriptable && pump_js {
            if let Some(wake_ms) = page.next_wakeup_ms() {
                let wait = Duration::from_millis(wake_ms.saturating_sub(unix_ms()));
                timeout = Some(timeout.map(|t| t.min(wait)).unwrap_or(wait));
            }
        }
        if content_view {
            timeout = Some(
                timeout
                    .map(|t| t.min(content_refresh))
                    .unwrap_or(content_refresh),
            );
        }
        if scriptable && page.audio.output_running() && pump_js {
            let wait = Duration::from_millis(20);
            timeout = Some(timeout.map(|t| t.min(wait)).unwrap_or(wait));
        }

        window.poll(timeout)?;
        last_poll_return = Some(Instant::now());

        if scriptable {
            if let Some(rt) = js_runtime.as_mut() {
                let now_ms = unix_ms();
                let mut profile = None;
                if pump_js {
                    // The live page mounts its lazy chunks (and the console
                    // router) as dynamic `<script>` elements; pump them each
                    // turn, or their onload never fires and the mount waits
                    // for ever. pump_page also drains the async turn that a
                    // loaded script's onload/promise queues.
                    let pumped: Result<
                        (usize, jawn_web::DynamicAssetReport, jawn_web::PumpProfile),
                        jawn_web::JsError,
                    > = match url_arg.as_deref() {
                        Some(url) => page
                            .pump_page_timed(&mut **rt, url, &host_policy.scripts, 1024, now_ms),
                        None => page
                            .pump_async_at_timed(&mut **rt, 1024, now_ms)
                            .map(|(events, profile)| {
                                (events, jawn_web::DynamicAssetReport::default(), profile)
                            }),
                    };
                    match pumped {
                        Ok((_, _, turn)) => profile = Some(turn),
                        Err(error) => {
                            // A throwing timer/job is contained per turn; the host and
                            // compositor keep running (A4.1 watchdog/error containment).
                            // Repeated identical failures are throttled so a stuck page
                            // cannot bloat the host log.
                            let message = format!("jawn-web: pump: {error}");
                            if let Some(line) = pump_log.record(&message, now_ms) {
                                eprintln!("{line}");
                            }
                        }
                    }
                }
                let mut pump_paint_us = 0u64;
                if page.is_dirty() && visible {
                    let paint_start = Instant::now();
                    let invalidation = page.take_invalidation();
                    if invalidation.style {
                        page.refresh_styles();
                    }
                    let (w, h) = (window.width(), window.height());
                    retained.paint_frame(&mut page, w as i32, h as i32, &mut frame);
                    let _ = present_frame(&mut window, &frame);
                    pump_paint_us = paint_start.elapsed().as_micros() as u64;
                }
                if let Some(turn) = profile {
                    trace_turns += 1;
                    if trace && turn.total_us >= trace_slow_ms * 1000 {
                        eprintln!(
                            "jawn-web trace: pump turn={} total_ms={:.1} anim_ms={:.1} xhr_ms={:.1} ws_ms={:.1} timers_ms={:.1} timers={} raf_ms={:.1} raf={} jobs_ms={:.1} gc_ms={:.1} dynamic_ms={:.1} passes={} slow_timer={} slow_timer_ms={:.1} slow_timer_interval={} paint_ms={:.1} next_wakeup_ms={:?}",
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
                            pump_paint_us as f64 / 1000.0,
                            page.next_wakeup_ms(),
                        );
                    }
                }
                if page.audio.output_running() && pump_js {
                    let frames = (page.audio.sample_rate() as usize / 50).max(64);
                    if page.audio.pump_output(frames).is_none() {
                        eprintln!("jawn-web: audio output stopped (the player child exited)");
                    }
                }
            }
        }
        if trace {
            for entry in page.take_console() {
                eprintln!("jawn-web trace: console {:?} {}", entry.level, entry.message);
            }
        }
    }
    println!("presented {}x{} page in {:?}", window.width(), window.height(), title);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pump_error_log_throttle_keeps_a_new_message_and_aggregates_repeats() {
        let mut throttle = LogThrottle::new(10_000);
        assert_eq!(throttle.record("a", 1_000).as_deref(), Some("a"));
        assert_eq!(throttle.record("a", 2_000), None);
        assert_eq!(throttle.record("a", 3_000), None);
        assert_eq!(
            throttle.record("a", 11_000).as_deref(),
            Some("a (repeated 3 more time(s) since the last line)")
        );
        assert_eq!(throttle.record("b", 12_000).as_deref(), Some("b"));
        assert_eq!(throttle.record("b", 13_000), None);
        assert_eq!(
            throttle.record("b", 22_000).as_deref(),
            Some("b (repeated 2 more time(s) since the last line)")
        );
    }

    #[test]
    fn window_identity_follows_the_content_view_or_window_id() {
        assert_eq!(
            host_window_identity(true, "jawnos-window:window_10", "x"),
            "jawnos-window:window_10"
        );
        assert_eq!(
            host_window_identity(false, "jawnos-window:window_10", " jawnos-desktop "),
            "jawnos-desktop"
        );
        assert_eq!(host_window_identity(false, "", ""), "");
    }

    #[test]
    fn content_view_identity_accepts_bare_and_prefixed_ids() {
        assert_eq!(content_view_app_id("window_10"), "jawnos-window:window_10");
        assert_eq!(
            content_view_app_id("jawnos-window:window_10"),
            "jawnos-window:window_10"
        );
        assert_eq!(content_view_app_id("  "), "");
        assert_eq!(content_view_page_id("jawnos-window:window_10"), "window_10");
        assert_eq!(content_view_page_id("window_10 Inbox"), "window_10");
        assert_eq!(content_view_page_id("   "), "");
    }

    #[test]
    fn rect_parser_accepts_the_row_geometry() {
        assert_eq!(parse_rect_parts("10,20,500,400"), Some((500, 400)));
        assert_eq!(parse_rect_parts("0,0,320,200"), Some((320, 200)));
        assert_eq!(parse_rect_parts("10,20,0,400"), None);
        assert_eq!(parse_rect_parts("10,20,500"), None);
        assert_eq!(parse_rect_parts("bad"), None);
    }

    #[test]
    fn hidden_content_views_freeze_their_js_pump_but_legacy_hosts_do_not() {
        // Bound solo content view: pump page JS only while the row is shown.
        assert!(content_view_js_pump_allowed(true, true));
        assert!(!content_view_js_pump_allowed(true, false));
        // Legacy/demo toplevels are not bound to a compositor row and always pump.
        assert!(content_view_js_pump_allowed(false, true));
        assert!(content_view_js_pump_allowed(false, false));
    }

    #[test]
    fn isolated_host_binds_to_a_row_only_with_a_page_id() {
        assert!(isolated_host_row_bound(true, "window_10"));
        assert!(!isolated_host_row_bound(true, ""));
        assert!(!isolated_host_row_bound(false, "window_10"));
        // A bound isolated view freezes exactly like the first-party content view.
        assert!(!content_view_js_pump_allowed(
            isolated_host_row_bound(true, "window_10"),
            false
        ));
        assert!(content_view_js_pump_allowed(
            isolated_host_row_bound(false, "window_10"),
            false
        ));
    }

    #[test]
    fn page_row_state_follows_visible_and_occluded_rows() {
        let line = r#"{"ok":true,"active_desk":1,"usable":[0,0,1280,690],"windows":[{"kind":"page","id":"window_10","app":"mail","title":"Inbox","x":40,"y":70,"w":500,"h":400,"focused":false,"mapped":true,"visible":true,"occluded":false,"minimized":false,"desk":1,"stack":5},{"kind":"page","id":"window_11","app":"notes","title":"Notes","x":0,"y":0,"w":500,"h":400,"focused":false,"mapped":true,"visible":true,"occluded":true,"minimized":false,"desk":1,"stack":6},{"kind":"page","id":"window_12","app":"clock","title":"Clock","x":0,"y":0,"w":500,"h":400,"focused":false,"mapped":true,"visible":true,"occluded":false,"minimized":false,"desk":2,"stack":7}]}"#;
        let shown = page_row_state(line, "window_10");
        assert!(shown.found && shown.visible);
        assert_eq!((shown.width, shown.height), (500, 400));
        let occluded = page_row_state(line, "window_11");
        assert!(occluded.found && !occluded.visible);
        let off_desk = page_row_state(line, "window_12");
        assert!(off_desk.found && !off_desk.visible);
        assert!(!page_row_state(line, "window_99").found);
        assert!(page_row_state("not json", "window_10").visible);
    }

    #[test]
    fn page_actions_are_filtered_by_page_id() {
        let line = r#"{"ok":true,"actions":[{"id":"window_10","action":"close"},{"id":"window_11","action":"minimize"},{"id":"window_10","action":"fullscreen"}]}"#;
        assert_eq!(
            actions_for_page(line, "window_10"),
            vec![ViewAction::Close, ViewAction::Fullscreen]
        );
        assert_eq!(
            actions_for_page(line, "window_11"),
            vec![ViewAction::Minimize]
        );
        assert!(actions_for_page(line, "window_99").is_empty());
        assert!(parse_actions_line("{\"ok\":true,\"actions\":[]}").is_empty());
    }
}

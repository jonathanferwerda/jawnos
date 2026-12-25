//! `jawn-web`: render an HTML/CSS document with JawnOS's own web engine.
//!
//!   jawn-web render [--width N] [--height N] [--out FILE] [--url URL] [--runtime NAME] [FILE]
//!   jawn-web host   [--width N] [--height N] [--seconds N] [--title TEXT] [--url URL]
//!                   [--runtime NAME] [--first-party] [--route-bridge] [FILE]
//!   jawn-web --content-process --ipc-stdio --site ORIGIN --profile PROFILE
//!                   [--sandbox NAME] [--no-network] [--no-route-bridge]
//!                   [--read-root PATH] [--write-root PATH] [--device NAME]
//!
//! `render` writes a binary PPM (to stdout without `--out`). `host` presents the
//! page in one Wayland toplevel through `jawn-ui`'s Wayland adapter and stays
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

use jawn_ui::Color;

fn usage() {
    println!(
        "usage: jawn-web [render|host] [--width N] [--height N] [--out FILE] \
         [--seconds N] [--title TEXT] [--runtime NAME] [--url URL] \
         [--first-party] [--route-bridge] [FILE]"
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
fn present_frame(
    window: &mut jawn_ui::WaylandWindow,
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
    let mut page = jawn_web::Page::parse(&html);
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
        let frame = page.frame(width as i32, height as i32);
        let bytes = ppm(&frame);
        match out {
            Some(path) => std::fs::write(path, bytes)?,
            None => io::stdout().write_all(&bytes)?,
        }
        return Ok(());
    }

    let mut window = jawn_ui::WaylandWindow::open(&title, width, height)?;
    let mut frame = page.frame(window.width() as i32, window.height() as i32);
    present_frame(&mut window, &frame)?;
    let deadline = seconds.map(|s| Instant::now() + Duration::from_secs_f32(s.max(0.0)));
    while window.is_running() {
        if let Some((new_width, new_height)) = window.take_resize() {
            if new_width > 0 && new_height > 0 {
                frame = page.frame(new_width as i32, new_height as i32);
                present_frame(&mut window, &frame)?;
            }
        }
        let events = window.take_input();
        if !events.is_empty() {
            let (w, h) = (window.width() as i32, window.height() as i32);
            let boxes = jawn_web::layout_element_boxes(
                &page.document(),
                &page.stylesheet,
                w,
                h,
            );
            let mut handled = false;
            for event in &events {
                if scriptable {
                    if let Some(rt) = js_runtime.as_mut() {
                        handled |= page.handle_input_to_js(&mut **rt, &boxes, event);
                    }
                } else {
                    handled |= page.dom.handle_input(&boxes, event);
                }
            }
            if handled || page.is_dirty() {
                frame = page.frame(w, h);
                let _ = present_frame(&mut window, &frame);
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

        // Sleep to the next timer/rAF/XHR wakeup; None means the page is idle
        // and the host blocks on input with zero timed frames.
        if scriptable {
            if let Some(wake_ms) = page.next_wakeup_ms() {
                let wait = Duration::from_millis(wake_ms.saturating_sub(unix_ms()));
                timeout = Some(timeout.map(|t| t.min(wait)).unwrap_or(wait));
            }
        }

        window.poll(timeout)?;

        if scriptable {
            if let Some(rt) = js_runtime.as_mut() {
                let now_ms = unix_ms();
                if let Err(error) = page.pump_async_at(&mut **rt, 1024, now_ms) {
                    // A throwing timer/job is contained per turn; the host and
                    // compositor keep running (A4.1 watchdog/error containment).
                    eprintln!("jawn-web: pump: {error}");
                }
                if page.is_dirty() {
                    let (w, h) = (window.width(), window.height());
                    frame = page.frame(w as i32, h as i32);
                    let _ = present_frame(&mut window, &frame);
                }
            }
        }
    }
    println!("presented {}x{} page in {:?}", window.width(), window.height(), title);
    Ok(())
}

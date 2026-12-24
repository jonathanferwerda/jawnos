//! `jawn-web`: render an HTML/CSS document with JawnOS's own web engine.
//!
//!   jawn-web render [--width N] [--height N] [--out FILE] [FILE]
//!   jawn-web host   [--width N] [--height N] [--seconds N] [--title TEXT] [FILE]
//!
//! `render` writes a binary PPM (to stdout without `--out`). `host` presents the
//! page in one Wayland toplevel through `jawn-ui`'s Wayland adapter and stays
//! until the window closes or `--seconds` runs out. A missing FILE (or `-`)
//! reads the HTML from stdin.

use std::io::{self, Read, Write};
use std::time::{Duration, Instant};

use jawn_ui::Color;

fn usage() {
    println!(
        "usage: jawn-web [render|host] [--width N] [--height N] [--out FILE] \
         [--seconds N] [--title TEXT] [FILE]"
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

fn main() -> Result<(), Box<dyn std::error::Error>> {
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

    let mut args = std::env::args().skip(1);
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
    // The Wayland viewer pumps layout/input; page-script host wiring is the
    // remaining A4.7 real-page step, so the backend is held for the process.
    let _js_runtime: Option<Box<dyn jawn_web::JsRuntime>> = match runtime_name.as_deref() {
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
    let page = jawn_web::Page::parse(&html);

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
    window.present(&frame)?;
    let deadline = seconds.map(|s| Instant::now() + Duration::from_secs_f32(s.max(0.0)));
    while window.is_running() {
        if let Some((new_width, new_height)) = window.take_resize() {
            if new_width > 0 && new_height > 0 {
                frame = page.frame(new_width as i32, new_height as i32);
                window.present(&frame)?;
            }
        }
        let _ = window.take_input();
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
        window.poll(timeout)?;
    }
    println!("presented {}x{} page in {:?}", window.width(), window.height(), title);
    Ok(())
}

//! `jawn-ui-host`: the runnable Wayland host for the UI engine spine.
//!
//! Opens one toplevel, applies a demo retained scene and runs the damage-driven
//! event loop. `--seconds` bounds the run; without it the host stays until the
//! toplevel is closed. Prints action lines emitted by clicks/keys and the
//! final presented-frame count.
//!
//!   jawn-ui-host [--title TEXT] [--width N] [--height N] [--seconds N]

use jawn_ui::{Color, Message, Rect, UiItem, UiState, WaylandHost};

fn usage() {
    println!("usage: jawn-ui-host [--title TEXT] [--width N] [--height N] [--seconds N]");
}

fn parse_u32(flag: &str, value: &str) -> u32 {
    match value.parse() {
        Ok(v) if v > 0 => v,
        _ => {
            eprintln!("jawn-ui-host: {flag} wants a positive integer");
            std::process::exit(2);
        }
    }
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut seconds: Option<f32> = None;
    let mut title = "jawn-ui host".to_string();
    let mut width: u32 = 320;
    let mut height: u32 = 200;
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--seconds" => {
                let value = args.next().ok_or("--seconds wants a number")?;
                seconds = Some(value.parse().map_err(|_| "--seconds wants a number")?);
            }
            "--title" => {
                title = args.next().ok_or("--title wants text")?;
            }
            "--width" => {
                let value = args.next().ok_or("--width wants a number")?;
                width = parse_u32("--width", &value);
            }
            "--height" => {
                let value = args.next().ok_or("--height wants a number")?;
                height = parse_u32("--height", &value);
            }
            "-h" | "--help" => {
                usage();
                return Ok(());
            }
            other => {
                // A bare number keeps the old example's `host 3` shape.
                if let Ok(secs) = other.parse::<f32>() {
                    seconds = Some(secs);
                } else {
                    eprintln!("jawn-ui-host: unknown argument: {other}");
                    usage();
                    std::process::exit(2);
                }
            }
        }
    }

    let mut app = WaylandHost::open(&title, width, height)?;
    let mut button = UiItem::button(
        "click",
        Rect::new(16, 60, 140, 28),
        "Click me",
        Color::rgba(40, 120, 200, 255),
        Color::WHITE,
        "host.click",
    );
    button.radius = 6;
    let state = UiState {
        app: "host".into(),
        title: title.clone(),
        revision: 1,
        items: vec![
            UiItem::panel("bg", Rect::new(0, 0, width as i32, height as i32), Color::BLACK),
            UiItem::text(
                "title",
                Rect::new(16, 16, width.saturating_sub(20) as i32, 24),
                &title,
                Color::WHITE,
                2,
            ),
            button,
            UiItem::text(
                "hint",
                Rect::new(16, 110, width.saturating_sub(20) as i32, 16),
                "click the button",
                Color::WHITE,
                1,
            ),
        ],
    };
    app.host_mut().set_state(&state);
    println!("opened {}x{}", app.host().width(), app.host().height());
    app.run(seconds)?;
    for action in app.take_actions() {
        println!("action: {}", Message::Action(action).to_line());
    }
    println!("presented {} frame(s)", app.host().frame_count());
    Ok(())
}

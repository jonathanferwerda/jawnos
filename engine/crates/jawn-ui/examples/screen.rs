//! Run a Manager protocol screen (UiState lines) on the live Wayland session.
//!
//! Build/run:
//!   cargo run --offline -p jawn-ui --features wayland --example screen -- widgets 30
//!
//! The screen reads `state` lines from a live bridge (`scripts/engine_ui_bridge.pl`
//! by default for the named app), applies them to a `Host` and sends the host's
//! `action` lines back on the bridge's stdin. It redraws only when a state line
//! changes the scene, so an idle screen produces zero frames. Omit the seconds
//! argument to stay until the toplevel closes.

use std::io::{BufRead, BufReader, Write};
use std::os::fd::AsRawFd;
use std::process::{ChildStdin, ChildStdout, Command, Stdio};
use std::time::{Duration, Instant};

use jawn_ui::{Message, WaylandHost};

struct Options {
    app: String,
    bridge_command: Option<String>,
    seconds: Option<f32>,
    width: u32,
    height: u32,
}

fn parse_options() -> Options {
    let mut options = Options {
        app: "widgets".into(),
        bridge_command: None,
        seconds: None,
        width: 480,
        height: 320,
    };
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut index = 0;
    while index < args.len() {
        match args[index].as_str() {
            "--app" => {
                if let Some(value) = args.get(index + 1) {
                    options.app = value.clone();
                    index += 2;
                } else {
                    eprintln!("--app needs a name");
                    std::process::exit(2);
                }
            }
            "--bridge-command" => {
                if let Some(value) = args.get(index + 1) {
                    options.bridge_command = Some(value.clone());
                    index += 2;
                } else {
                    eprintln!("--bridge-command needs a command");
                    std::process::exit(2);
                }
            }
            "--width" => {
                if let Some(value) = args.get(index + 1).and_then(|v| v.parse::<u32>().ok()) {
                    options.width = value.clamp(240, 4096);
                    index += 2;
                } else {
                    eprintln!("--width needs a number");
                    std::process::exit(2);
                }
            }
            "--height" => {
                if let Some(value) = args.get(index + 1).and_then(|v| v.parse::<u32>().ok()) {
                    options.height = value.clamp(180, 4096);
                    index += 2;
                } else {
                    eprintln!("--height needs a number");
                    std::process::exit(2);
                }
            }
            value => {
                if options.seconds.is_none() {
                    options.seconds = value.parse().ok();
                }
                index += 1;
            }
        }
    }
    options
}

fn apply_line(app: &mut WaylandHost, line: &str) -> bool {
    match Message::parse_line(line.trim()) {
        Ok(Message::State(state)) => {
            app.host_mut().set_state(&state);
            true
        }
        _ => false,
    }
}

fn read_initial_state(reader: &mut BufReader<ChildStdout>, app: &mut WaylandHost) -> bool {
    loop {
        let mut line = String::new();
        match reader.read_line(&mut line) {
            Ok(0) | Err(_) => return false,
            Ok(_) => {
                if apply_line(app, &line) {
                    return true;
                }
            }
        }
    }
}

fn send_action(child_in: &mut ChildStdin, action: &jawn_ui::UiAction) -> Result<(), String> {
    writeln!(child_in, "{}", Message::Action(action.clone()).to_line())
        .map_err(|err| format!("bridge write: {err}"))?;
    child_in
        .flush()
        .map_err(|err| format!("bridge write: {err}"))
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let options = parse_options();
    if !options
        .app
        .chars()
        .all(|ch| ch.is_ascii_alphanumeric() || ch == '-' || ch == '_' || ch == '.')
    {
        eprintln!("screen: --app must be a simple app name");
        std::process::exit(2);
    }
    let mut app = WaylandHost::open("JawnOS Protocol Screen", options.width, options.height)?;
    let width = app.host().width();
    let height = app.host().height();
    let command = options.bridge_command.clone().unwrap_or_else(|| {
        format!(
            "perl scripts/engine_ui_bridge.pl --app {} --width {} --height {}",
            options.app, width, height
        )
    });

    let mut child = Command::new("sh")
        .arg("-c")
        .arg(&command)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .map_err(|err| format!("bridge command: {err}"))?;
    let mut child_in = child.stdin.take().ok_or("bridge command has no stdin")?;
    let child_out = child.stdout.take().ok_or("bridge command has no stdout")?;
    let out_fd = child_out.as_raw_fd();
    let mut reader = BufReader::new(child_out);
    let mut bridge_open = read_initial_state(&mut reader, &mut app);
    if !bridge_open {
        eprintln!("screen: the bridge produced no state line");
    }
    app.present_if_needed()?;

    let deadline = options
        .seconds
        .map(|seconds| Instant::now() + Duration::from_secs_f32(seconds.max(0.0)));
    while app.window().is_running() {
        for action in app.take_actions() {
            println!("action: {}", Message::Action(action.clone()).to_line());
            if bridge_open {
                send_action(&mut child_in, &action)?;
            }
        }
        if let Some(deadline) = deadline {
            if Instant::now() >= deadline {
                break;
            }
        }
        let wait = deadline.map(|deadline| deadline.saturating_duration_since(Instant::now()));
        if bridge_open {
            let (_, ready) = app.pump_with_fd(wait, out_fd)?;
            if ready {
                loop {
                    let mut line = String::new();
                    match reader.read_line(&mut line) {
                        Ok(0) => {
                            bridge_open = false;
                            break;
                        }
                        Ok(_) => {
                            apply_line(&mut app, &line);
                        }
                        Err(err) => {
                            eprintln!("bridge read: {err}");
                            bridge_open = false;
                            break;
                        }
                    }
                    if reader.buffer().is_empty() {
                        break;
                    }
                }
                app.present_if_needed()?;
            }
        } else {
            app.pump(wait)?;
        }
    }
    let _ = child.kill();
    let _ = child.wait();
    println!("presented {} frame(s)", app.host().frame_count());
    Ok(())
}

//! Run the native Coordinator screen on the live Wayland session.
//!
//! Build/run:
//!   cargo run --offline -p jawn-ui --features wayland --example coordinator -- 30
//!
//! By default the compositor state comes from
//! `scripts/engine_coordinator_bridge.pl --once` (override with
//! `--state-command`). Pass `--bridge-command CMD` (or `--bridge`) to keep one
//! live line session open instead of polling. The screen redraws only when the
//! rendered state changes; idle waits block on the Wayland socket and the bridge
//! pipe with no timer wakeups. Omit the seconds argument to stay until the
//! toplevel closes.

use std::io::{BufRead, BufReader, Write};
use std::os::fd::AsRawFd;
use std::process::{ChildStdin, ChildStdout, Command, Stdio};
use std::time::{Duration, Instant};

use jawn_ui::{CoordinatorScreen, Message, UiAction, UiState, WaylandHost};

struct Options {
    seconds: Option<f32>,
    state_command: String,
    bridge_command: Option<String>,
    interval: Duration,
}

fn parse_options() -> Options {
    let mut options = Options {
        seconds: None,
        state_command: "perl scripts/engine_coordinator_bridge.pl --once".into(),
        bridge_command: None,
        interval: Duration::from_millis(1000),
    };
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut index = 0;
    while index < args.len() {
        match args[index].as_str() {
            "--state-command" => {
                if let Some(value) = args.get(index + 1) {
                    options.state_command = value.clone();
                    index += 2;
                } else {
                    eprintln!("--state-command needs a command");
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
            "--bridge" => {
                options.bridge_command = Some("perl scripts/engine_coordinator_bridge.pl".into());
                index += 1;
            }
            "--interval-ms" => {
                if let Some(value) = args.get(index + 1).and_then(|v| v.parse::<u64>().ok()) {
                    options.interval = Duration::from_millis(value.max(200));
                    index += 2;
                } else {
                    eprintln!("--interval-ms needs a number");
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

fn fetch_state(command: &str) -> Result<CoordinatorScreen, String> {
    let output = Command::new("sh")
        .arg("-c")
        .arg(command)
        .output()
        .map_err(|err| format!("state command: {err}"))?;
    if !output.status.success() {
        return Err(format!(
            "state command failed: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    let text = String::from_utf8_lossy(&output.stdout);
    CoordinatorScreen::from_list_line(&text)
}

fn apply_screen(
    app: &mut WaylandHost,
    screen: &CoordinatorScreen,
    last_ui: &mut Option<UiState>,
    last_size: &mut (i32, i32),
) -> Result<bool, String> {
    let size = (app.host().width() as i32, app.host().height() as i32);
    let ui = screen.to_state(size.0, size.1);
    if *last_size != size || last_ui.as_ref() != Some(&ui) {
        app.host_mut().set_state(&ui);
        app.present_if_needed()?;
        *last_ui = Some(ui);
        *last_size = size;
        return Ok(true);
    }
    Ok(false)
}

fn read_bridge_state(reader: &mut BufReader<ChildStdout>) -> Option<CoordinatorScreen> {
    loop {
        let mut line = String::new();
        match reader.read_line(&mut line) {
            Ok(0) | Err(_) => return None,
            Ok(_) => {
                if let Ok(screen) = CoordinatorScreen::from_list_line(&line) {
                    return Some(screen);
                }
            }
        }
    }
}

fn send_bridge_action(child_in: &mut ChildStdin, action: &UiAction) -> Result<(), String> {
    writeln!(child_in, "{}", Message::Action(action.clone()).to_line())
        .map_err(|err| format!("bridge write: {err}"))?;
    child_in.flush().map_err(|err| format!("bridge write: {err}"))
}

fn drain_actions(app: &mut WaylandHost, mut send: impl FnMut(&UiAction) -> Result<(), String>) -> Result<(), String> {
    for action in app.take_actions() {
        println!("action: {}", Message::Action(action.clone()).to_line());
        send(&action)?;
    }
    Ok(())
}

fn run_bridge(options: &Options, command: &str) -> Result<(), Box<dyn std::error::Error>> {
    let mut child = Command::new("sh")
        .arg("-c")
        .arg(command)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .map_err(|err| format!("bridge command: {err}"))?;
    let mut child_in = child.stdin.take().ok_or("bridge command has no stdin")?;
    let child_out = child.stdout.take().ok_or("bridge command has no stdout")?;
    let out_fd = child_out.as_raw_fd();
    let mut reader = BufReader::new(child_out);
    let mut app = WaylandHost::open_with_app_id(
        "JawnOS Coordinator",
        "jawnos-coordinator",
        720,
        32,
    )?;
    let mut screen = match read_bridge_state(&mut reader) {
        Some(screen) => screen,
        None => {
            eprintln!("bridge: no state line, showing the offline coordinator");
            CoordinatorScreen::offline()
        }
    };
    let mut last_ui: Option<UiState> = None;
    let mut last_size = (0, 0);
    apply_screen(&mut app, &screen, &mut last_ui, &mut last_size)?;

    let end = options
        .seconds
        .map(|seconds| Instant::now() + Duration::from_secs_f32(seconds.max(0.0)));
    let mut bridge_open = true;
    while app.window().is_running() {
        let wait = match end {
            Some(deadline) => {
                let now = Instant::now();
                if now >= deadline {
                    break;
                }
                Some(deadline - now)
            }
            None => None,
        };
        let (events, ready) = if bridge_open {
            app.pump_with_fd(wait, out_fd)?
        } else {
            app.pump(wait).map(|events| (events, false))?
        };
        if !app.window().is_running() {
            break;
        }
        drain_actions(&mut app, |action| send_bridge_action(&mut child_in, action))?;
        if bridge_open && ready {
            if let Some(next) = read_bridge_state(&mut reader) {
                screen = next;
                apply_screen(&mut app, &screen, &mut last_ui, &mut last_size)?;
            } else {
                bridge_open = false;
            }
        }
        if events == 0 && !ready {
            if let Some(deadline) = end {
                if Instant::now() >= deadline {
                    break;
                }
            }
        }
    }
    Ok(())
}

fn run_poll(options: &Options) -> Result<(), Box<dyn std::error::Error>> {
    let mut app = WaylandHost::open_with_app_id(
        "JawnOS Coordinator",
        "jawnos-coordinator",
        720,
        32,
    )?;
    let mut screen = fetch_state(&options.state_command)?;
    let mut last_ui: Option<UiState> = None;
    let mut last_size = (0, 0);
    apply_screen(&mut app, &screen, &mut last_ui, &mut last_size)?;
    let end = options
        .seconds
        .map(|seconds| Instant::now() + Duration::from_secs_f32(seconds.max(0.0)));
    let mut next_poll = Instant::now() + options.interval;
    while app.window().is_running() {
        let now = Instant::now();
        let wait = if let Some(deadline) = end {
            if now >= deadline {
                break;
            }
            Some(options.interval.min(deadline - now))
        } else {
            Some(options.interval)
        };
        let events = app.pump(wait)?;
        if !app.window().is_running() {
            break;
        }
        if let Ok(action) = drain_actions(&mut app, |action| {
            println!("action: {}", Message::Action(action.clone()).to_line());
            Ok(())
        }) {
            let _ = action;
        }
        if events == 0 || Instant::now() >= next_poll {
            next_poll = Instant::now() + options.interval;
            if let Ok(next) = fetch_state(&options.state_command) {
                screen = next;
                apply_screen(&mut app, &screen, &mut last_ui, &mut last_size)?;
            }
        }
        if let Some(deadline) = end {
            if Instant::now() >= deadline {
                break;
            }
        }
    }
    Ok(())
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let options = parse_options();
    if let Some(command) = options.bridge_command.clone() {
        return run_bridge(&options, &command);
    }
    run_poll(&options)
}

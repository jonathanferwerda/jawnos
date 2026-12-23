//! Run the native Clock screen on the live Wayland session.
//!
//! Build/run:
//!   cargo run --offline -p jawn-ui --features wayland --example clock -- 30
//!
//! By default the state comes from the existing Manager clock route through
//! `scripts/engine_clock_state.pl` (override with `--state-command`). Pass
//! `--bridge-command CMD` (or `--bridge` for `scripts/engine_clock_bridge.pl`)
//! to keep one live line bridge open instead of polling it. The screen redraws
//! only when the rendered state changes: the minute boundary, a timer countdown
//! second, or a Manager refresh that actually changed something. Omit the
//! seconds argument to stay until the toplevel closes.

use std::io::{BufRead, BufReader, Write};
use std::os::fd::AsRawFd;
use std::process::{ChildStdin, ChildStdout, Command, Stdio};
use std::time::{Duration, Instant};

use jawn_ui::{system_now_ms, ClockScreen, Message, UiAction, UiState, WaylandHost};

struct Options {
    seconds: Option<f32>,
    state_command: String,
    bridge_command: Option<String>,
    interval: Duration,
}

fn parse_options() -> Options {
    let mut options = Options {
        seconds: None,
        state_command: "perl scripts/engine_clock_state.pl".into(),
        bridge_command: None,
        interval: Duration::from_millis(15_000),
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
                options.bridge_command = Some("perl scripts/engine_clock_bridge.pl".into());
                index += 1;
            }
            "--interval-ms" => {
                if let Some(value) = args.get(index + 1).and_then(|v| v.parse::<u64>().ok()) {
                    options.interval = Duration::from_millis(value.max(500));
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

fn fetch_state(command: &str) -> Result<ClockScreen, String> {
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
    ClockScreen::from_state_line(&text)
}

fn apply_screen(
    app: &mut WaylandHost,
    screen: &ClockScreen,
    last_ui: &mut Option<UiState>,
    last_size: &mut (i32, i32),
) -> Result<(), String> {
    let size = (app.host().width() as i32, app.host().height() as i32);
    let ui = screen.to_state(size.0, size.1);
    if *last_size != size || last_ui.as_ref() != Some(&ui) {
        app.host_mut().set_state(&ui);
        app.present_if_needed()?;
        *last_ui = Some(ui);
        *last_size = size;
    }
    Ok(())
}

fn read_bridge_state(reader: &mut BufReader<ChildStdout>) -> Option<ClockScreen> {
    loop {
        let mut line = String::new();
        match reader.read_line(&mut line) {
            Ok(0) | Err(_) => return None,
            Ok(_) => {
                if let Ok(screen) = ClockScreen::from_state_line(&line) {
                    return Some(screen);
                }
            }
        }
    }
}

fn send_bridge_action(child_in: &mut ChildStdin, action: &UiAction) -> Result<(), String> {
    writeln!(child_in, "{}", Message::Action(action.clone()).to_line())
        .map_err(|err| format!("bridge write: {err}"))?;
    child_in
        .flush()
        .map_err(|err| format!("bridge write: {err}"))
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
    let mut bridge_open = true;

    let mut app = WaylandHost::open("JawnOS Clock", 480, 320)?;
    let mut screen = match read_bridge_state(&mut reader) {
        Some(screen) => screen,
        None => {
            eprintln!("bridge: no state line, showing the local clock");
            bridge_open = false;
            ClockScreen::at(system_now_ms())
        }
    };
    let mut clock_offset = if screen.offline {
        0
    } else {
        screen.now_ms - system_now_ms()
    };
    if !screen.offline {
        screen.set_now(system_now_ms() + clock_offset);
    }
    let mut last_ui: Option<UiState> = None;
    let mut last_size = (0, 0);
    apply_screen(&mut app, &screen, &mut last_ui, &mut last_size)?;

    let end = options
        .seconds
        .map(|seconds| Instant::now() + Duration::from_secs_f32(seconds.max(0.0)));
    let mut next_tick = Instant::now() + Duration::from_millis(screen.next_wake_ms());
    while app.window().is_running() {
        for action in app.take_actions() {
            let refresh = action.value.as_deref() == Some("clock.refresh");
            println!("action: {}", Message::Action(action.clone()).to_line());
            if refresh {
                send_bridge_action(&mut child_in, &action)?;
            }
        }
        if end.map_or(false, |end| Instant::now() >= end) {
            break;
        }
        if Instant::now() >= next_tick {
            screen.set_now(system_now_ms() + clock_offset);
            apply_screen(&mut app, &screen, &mut last_ui, &mut last_size)?;
            if screen.timer_ended() {
                let refresh = UiAction::press(0, "refresh", "clock.refresh");
                let _ = send_bridge_action(&mut child_in, &refresh);
            }
            next_tick = Instant::now() + Duration::from_millis(screen.next_wake_ms());
        }
        let mut wake = next_tick;
        if let Some(end) = end {
            wake = wake.min(end);
        }
        let wait = wake.saturating_duration_since(Instant::now());
        let wait = if wait.is_zero() {
            Some(Duration::ZERO)
        } else {
            Some(wait)
        };
        let ready = if bridge_open {
            let (_, ready) = app.pump_with_fd(wait, out_fd)?;
            ready
        } else {
            let _ = app.pump(wait)?;
            false
        };
        if ready && bridge_open {
            loop {
                let mut line = String::new();
                match reader.read_line(&mut line) {
                    Ok(0) => {
                        bridge_open = false;
                        break;
                    }
                    Ok(_) => {
                        if let Ok(mut fresh) = ClockScreen::from_state_line(&line) {
                            clock_offset = fresh.now_ms - system_now_ms();
                            fresh.set_now(system_now_ms() + clock_offset);
                            screen = fresh;
                            apply_screen(&mut app, &screen, &mut last_ui, &mut last_size)?;
                        }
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
        }
        apply_screen(&mut app, &screen, &mut last_ui, &mut last_size)?;
    }
    let _ = child.kill();
    let _ = child.wait();
    println!("presented {} frame(s)", app.host().frame_count());
    Ok(())
}

fn run_polling(options: &Options) -> Result<(), Box<dyn std::error::Error>> {
    let mut app = WaylandHost::open("JawnOS Clock", 480, 320)?;
    let mut screen = match fetch_state(&options.state_command) {
        Ok(screen) => screen,
        Err(err) => {
            eprintln!("{err}");
            ClockScreen::at(system_now_ms())
        }
    };
    let mut clock_offset = if screen.offline {
        0
    } else {
        screen.now_ms - system_now_ms()
    };
    if !screen.offline {
        screen.set_now(system_now_ms() + clock_offset);
    }
    let mut last_ui: Option<UiState> = None;
    let mut last_size = (0, 0);
    apply_screen(&mut app, &screen, &mut last_ui, &mut last_size)?;

    let end = options
        .seconds
        .map(|seconds| Instant::now() + Duration::from_secs_f32(seconds.max(0.0)));
    let mut next_refresh = Instant::now() + options.interval;
    let mut next_tick = Instant::now() + Duration::from_millis(screen.next_wake_ms());
    while app.window().is_running() {
        for action in app.take_actions() {
            let refresh = action.value.as_deref() == Some("clock.refresh");
            println!("action: {}", Message::Action(action).to_line());
            if refresh {
                next_refresh = Instant::now();
            }
        }
        if end.map_or(false, |end| Instant::now() >= end) {
            break;
        }
        if Instant::now() >= next_refresh {
            match fetch_state(&options.state_command) {
                Ok(mut fresh) => {
                    clock_offset = fresh.now_ms - system_now_ms();
                    fresh.set_now(system_now_ms() + clock_offset);
                    screen = fresh;
                    apply_screen(&mut app, &screen, &mut last_ui, &mut last_size)?;
                }
                Err(err) => {
                    eprintln!("{err}");
                    if !screen.offline {
                        screen = ClockScreen::at(system_now_ms());
                        apply_screen(&mut app, &screen, &mut last_ui, &mut last_size)?;
                    }
                }
            }
            next_refresh = Instant::now() + options.interval;
        }
        if Instant::now() >= next_tick {
            screen.set_now(system_now_ms() + clock_offset);
            apply_screen(&mut app, &screen, &mut last_ui, &mut last_size)?;
            if screen.timer_ended() {
                next_refresh = Instant::now();
            }
            next_tick = Instant::now() + Duration::from_millis(screen.next_wake_ms());
        }
        let mut wake = next_tick.min(next_refresh);
        if let Some(end) = end {
            wake = wake.min(end);
        }
        let wait = wake.saturating_duration_since(Instant::now());
        app.pump(if wait.is_zero() {
            Some(Duration::ZERO)
        } else {
            Some(wait)
        })?;
        apply_screen(&mut app, &screen, &mut last_ui, &mut last_size)?;
    }
    println!("presented {} frame(s)", app.host().frame_count());
    Ok(())
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let options = parse_options();
    if let Some(command) = options.bridge_command.clone() {
        return run_bridge(&options, &command);
    }
    run_polling(&options)
}

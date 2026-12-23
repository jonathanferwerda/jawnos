//! Run the native Clock screen on the live Wayland session.
//!
//! Build/run:
//!   cargo run --offline -p jawn-ui --features wayland --example clock -- 30
//!
//! The state comes from the existing Manager clock route through
//! `scripts/engine_clock_state.pl` (override with `--state-command`). The screen
//! redraws only when the rendered state changes: the minute boundary, a timer
//! countdown second, or a Manager refresh that actually changed something.
//! Omit the seconds argument to stay until the toplevel closes.

use std::process::Command;
use std::time::{Duration, Instant};

use jawn_ui::{system_now_ms, ClockScreen, Message, UiState, WaylandHost};

struct Options {
    seconds: Option<f32>,
    state_command: String,
    interval: Duration,
}

fn parse_options() -> Options {
    let mut options = Options {
        seconds: None,
        state_command: "perl scripts/engine_clock_state.pl".into(),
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

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let options = parse_options();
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

//! Run a Manager protocol screen or the coordinator as one Wayland window.
//!
//! Build/run:
//!   cargo run --offline -p jawn-ui --features wayland --example screen -- widgets 30
//!   cargo run --offline -p jawn-ui --features wayland --example screen -- \
//!       --mode solo --app widgets --window-id window_10 30
//!   cargo run --offline -p jawn-ui --features wayland --example screen -- \
//!       --mode coordinator 30
//!
//! A solo window binds its surface to its reported page-window row through the
//! `jawnos-window:<id>` app_id (`--window-id`) and reads `state` lines from
//! `scripts/engine_ui_bridge.pl`; a coordinator window advertises
//! `jawnos-coordinator` and reads the compositor list through
//! `scripts/engine_coordinator_bridge.pl`. The window carries one profile, so
//! an action `window.mode:solo`, `window.mode:coordinator` or
//! `window.mode:switch` changes that window's mode at runtime (the title and
//! app_id follow, and the bridge is respawned for the new screen). Omit the
//! seconds argument to stay until the toplevel closes.

use std::io::{BufRead, BufReader, Write};
use std::os::fd::{AsRawFd, RawFd};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::time::{Duration, Instant};

use jawn_ui::{
    action_switches_mode, CoordinatorScreen, Message, ScreenMode, UiAction, WaylandHost,
    WindowProfile,
};

struct Options {
    profile: WindowProfile,
    seconds: Option<f32>,
    width: Option<u32>,
    height: Option<u32>,
    solo_bridge: Option<String>,
    coordinator_bridge: Option<String>,
}

fn usage_error(message: &str) -> ! {
    eprintln!("{message}");
    std::process::exit(2);
}

fn parse_options() -> Options {
    let mut mode = ScreenMode::Solo;
    let mut app = "widgets".to_string();
    let mut app_set = false;
    let mut window_id = String::new();
    let mut title = String::new();
    let mut seconds = None;
    let mut width = None;
    let mut height = None;
    let mut bridge_command = None;
    let mut solo_bridge = None;
    let mut coordinator_bridge = None;

    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut index = 0;
    while index < args.len() {
        match args[index].as_str() {
            "--mode" => {
                let value = args.get(index + 1).map(String::as_str).unwrap_or("");
                mode = ScreenMode::parse(value)
                    .unwrap_or_else(|| usage_error("--mode needs solo or coordinator"));
                index += 2;
            }
            "--app" => {
                let value = args.get(index + 1)
                    .unwrap_or_else(|| usage_error("--app needs a name"));
                app = value.clone();
                app_set = true;
                index += 2;
            }
            "--window-id" => {
                let value = args.get(index + 1)
                    .unwrap_or_else(|| usage_error("--window-id needs an id"));
                window_id = value.clone();
                index += 2;
            }
            "--title" => {
                let value = args.get(index + 1)
                    .unwrap_or_else(|| usage_error("--title needs text"));
                title = value.clone();
                index += 2;
            }
            "--bridge-command" => {
                let value = args.get(index + 1)
                    .unwrap_or_else(|| usage_error("--bridge-command needs a command"));
                bridge_command = Some(value.clone());
                index += 2;
            }
            "--solo-bridge" => {
                let value = args.get(index + 1)
                    .unwrap_or_else(|| usage_error("--solo-bridge needs a command"));
                solo_bridge = Some(value.clone());
                index += 2;
            }
            "--coordinator-bridge" => {
                let value = args.get(index + 1)
                    .unwrap_or_else(|| usage_error("--coordinator-bridge needs a command"));
                coordinator_bridge = Some(value.clone());
                index += 2;
            }
            "--width" => {
                let value = args.get(index + 1).and_then(|v| v.parse::<u32>().ok())
                    .unwrap_or_else(|| usage_error("--width needs a number"));
                width = Some(value.clamp(1, 4096));
                index += 2;
            }
            "--height" => {
                let value = args.get(index + 1).and_then(|v| v.parse::<u32>().ok())
                    .unwrap_or_else(|| usage_error("--height needs a number"));
                height = Some(value.clamp(1, 4096));
                index += 2;
            }
            value => {
                if let Ok(parsed) = value.parse::<f32>() {
                    if seconds.is_none() {
                        seconds = Some(parsed);
                    }
                } else if !app_set {
                    app = value.to_string();
                    app_set = true;
                }
                index += 1;
            }
        }
    }
    if let Some(command) = bridge_command {
        match mode {
            ScreenMode::Solo => {
                if solo_bridge.is_none() {
                    solo_bridge = Some(command);
                }
            }
            ScreenMode::Coordinator => {
                if coordinator_bridge.is_none() {
                    coordinator_bridge = Some(command);
                }
            }
        }
    }
    let mut profile = WindowProfile::new(mode, &app, &window_id);
    profile.title = title;
    Options {
        profile,
        seconds,
        width,
        height,
        solo_bridge,
        coordinator_bridge,
    }
}

fn apply_line(session: &mut BridgeSession, app: &mut WaylandHost, line: &str) -> bool {
    match session.mode {
        ScreenMode::Solo => match Message::parse_line(line.trim()) {
            Ok(Message::State(state)) => {
                app.host_mut().set_state(&state);
                true
            }
            _ => false,
        },
        ScreenMode::Coordinator => match CoordinatorScreen::from_list_line(line.trim()) {
            Ok(screen) => {
                let (width, height) = (
                    app.host().width() as i32,
                    app.host().height() as i32,
                );
                app.host_mut().set_state(&screen.to_state(width, height));
                session.last_coord = Some(screen);
                session.last_size = (width, height);
                true
            }
            Err(_) => false,
        },
    }
}

struct BridgeSession {
    mode: ScreenMode,
    child: Child,
    child_in: ChildStdin,
    reader: BufReader<ChildStdout>,
    out_fd: RawFd,
    open: bool,
    last_coord: Option<CoordinatorScreen>,
    last_size: (i32, i32),
}

impl BridgeSession {
    fn spawn(
        mode: ScreenMode,
        profile: &WindowProfile,
        options: &Options,
        width: u32,
        height: u32,
    ) -> Result<BridgeSession, String> {
        let command = match mode {
            ScreenMode::Solo => options
                .solo_bridge
                .clone()
                .filter(|value| !value.trim().is_empty())
                .unwrap_or_else(|| {
                    format!(
                        "perl scripts/engine_ui_bridge.pl --app {} --width {} --height {}",
                        profile.app, width, height
                    )
                }),
            ScreenMode::Coordinator => options
                .coordinator_bridge
                .clone()
                .filter(|value| !value.trim().is_empty())
                .unwrap_or_else(|| "perl scripts/engine_coordinator_bridge.pl".into()),
        };
        let mut child = Command::new("sh")
            .arg("-c")
            .arg(&command)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .map_err(|err| format!("bridge command: {err}"))?;
        let child_in = child.stdin.take().ok_or("bridge command has no stdin")?;
        let child_out = child.stdout.take().ok_or("bridge command has no stdout")?;
        let out_fd = child_out.as_raw_fd();
        let reader = BufReader::new(child_out);
        Ok(BridgeSession {
            mode,
            child,
            child_in,
            reader,
            out_fd,
            open: true,
            last_coord: None,
            last_size: (width as i32, height as i32),
        })
    }

    fn stop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }

    /// Show the initial screen. Solo waits for the bridge's first state line;
    /// the coordinator starts with the offline bar and lets the first list line
    /// replace it when it arrives.
    fn apply_initial(&mut self, app: &mut WaylandHost) -> bool {
        match self.mode {
            ScreenMode::Solo => loop {
                let mut line = String::new();
                match self.reader.read_line(&mut line) {
                    Ok(0) | Err(_) => {
                        self.open = false;
                        return false;
                    }
                    Ok(_) => {
                        if apply_line(self, app, &line) {
                            return true;
                        }
                    }
                }
            },
            ScreenMode::Coordinator => {
                let (width, height) = (
                    app.host().width() as i32,
                    app.host().height() as i32,
                );
                let offline = CoordinatorScreen::offline();
                app.host_mut().set_state(&offline.to_state(width, height));
                self.last_coord = Some(offline);
                self.last_size = (width, height);
                true
            }
        }
    }

    fn send_action(&mut self, action: &UiAction) -> Result<(), String> {
        writeln!(
            self.child_in,
            "{}",
            Message::Action(action.clone()).to_line()
        )
        .map_err(|err| format!("bridge write: {err}"))?;
        self.child_in
            .flush()
            .map_err(|err| format!("bridge write: {err}"))
    }

    fn read_ready(&mut self, app: &mut WaylandHost) {
        loop {
            let mut line = String::new();
            match self.reader.read_line(&mut line) {
                Ok(0) => {
                    self.open = false;
                    break;
                }
                Ok(_) => {
                    apply_line(self, app, &line);
                }
                Err(err) => {
                    eprintln!("bridge read: {err}");
                    self.open = false;
                    break;
                }
            }
            if self.reader.buffer().is_empty() {
                break;
            }
        }
    }

    /// A coordinator window lays out a fresh bar for the new surface size.
    fn sync_size(&mut self, app: &mut WaylandHost) {
        if self.mode != ScreenMode::Coordinator {
            return;
        }
        let size = (app.host().width() as i32, app.host().height() as i32);
        if size == self.last_size {
            return;
        }
        if let Some(screen) = &self.last_coord {
            app.host_mut().set_state(&screen.to_state(size.0, size.1));
            self.last_size = size;
        }
    }
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut options = parse_options();
    if options.profile.app.is_empty()
        || !options
            .profile
            .app
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || ch == '-' || ch == '_' || ch == '.')
    {
        usage_error("screen: --app must be a simple app name");
    }
    let default_width = if options.profile.mode == ScreenMode::Coordinator {
        720
    } else {
        480
    };
    let default_height = if options.profile.mode == ScreenMode::Coordinator {
        32
    } else {
        320
    };
    let width = options.width.unwrap_or(default_width);
    let height = options.height.unwrap_or(default_height);

    let mut app = WaylandHost::open_with_app_id(
        &options.profile.window_title(),
        &options.profile.surface_app_id(),
        width,
        height,
    )?;
    let mut session = BridgeSession::spawn(
        options.profile.mode,
        &options.profile,
        &options,
        app.host().width(),
        app.host().height(),
    )?;
    let has_state = session.apply_initial(&mut app);
    if !has_state && options.profile.mode == ScreenMode::Solo {
        eprintln!("screen: the bridge produced no state line");
    }
    app.present_if_needed()?;

    let deadline = options
        .seconds
        .map(|seconds| Instant::now() + Duration::from_secs_f32(seconds.max(0.0)));
    while app.window().is_running() {
        for action in app.take_actions() {
            println!("action: {}", Message::Action(action.clone()).to_line());
            if action_switches_mode(&action) {
                let value = action.value.as_deref().unwrap_or("");
                if let Some(new_mode) = options.profile.apply_action(value) {
                    println!("mode: {}", new_mode.as_str());
                    session.stop();
                    app.set_window_identity(
                        &options.profile.window_title(),
                        &options.profile.surface_app_id(),
                    )?;
                    session = BridgeSession::spawn(
                        new_mode,
                        &options.profile,
                        &options,
                        app.host().width(),
                        app.host().height(),
                    )?;
                    let state = session.apply_initial(&mut app);
                    if !state && new_mode == ScreenMode::Solo {
                        eprintln!("screen: the bridge produced no state line");
                    }
                    app.present_if_needed()?;
                }
                continue;
            }
            if session.open {
                if let Err(err) = session.send_action(&action) {
                    eprintln!("{err}");
                    session.open = false;
                }
            }
        }
        if let Some(deadline) = deadline {
            if Instant::now() >= deadline {
                break;
            }
        }
        let wait = deadline.map(|deadline| deadline.saturating_duration_since(Instant::now()));
        if session.open {
            let (_, ready) = app.pump_with_fd(wait, session.out_fd)?;
            if ready {
                session.read_ready(&mut app);
                app.present_if_needed()?;
            }
            session.sync_size(&mut app);
            if app.host().needs_frame() {
                app.present_if_needed()?;
            }
        } else {
            app.pump(wait)?;
            session.sync_size(&mut app);
            if app.host().needs_frame() {
                app.present_if_needed()?;
            }
        }
    }
    session.stop();
    println!("presented {} frame(s)", app.host().frame_count());
    Ok(())
}

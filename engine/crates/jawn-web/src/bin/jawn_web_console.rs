//! A first-party JS console over the `jawn-web` runtime seam (A4.10.2).
//!
//!   jawn-web-console [--url URL] [--runtime NAME]
//!
//! Build: `cargo build --offline -p jawn-web --features jawnjs --bin jawn-web-console`
//! Reads a line at a time from stdin, evaluates it in one persistent runtime
//! gated by the first-party console policy, and prints console output and the
//! inspected result. In a pty session Ctrl+C interrupts a running eval or
//! clears the pending line, and Ctrl+D/EOF closes the session; `:quit` exits
//! and `:reset` drops pending input.

use std::io::{self, Read, Write};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

use jawn_web::{select_runtime, Console, JsConsoleLevel, PagePolicy};

/// Set by the SIGINT handler; the watcher turns it into the runtime interrupt
/// handle while an eval runs, and the prompt loop clears the pending line while
/// idle.
static INTERRUPTED: AtomicBool = AtomicBool::new(false);
/// True while `Console::evaluate` is on the stack.
static EVALUATING: AtomicBool = AtomicBool::new(false);

fn level_prefix(level: JsConsoleLevel) -> &'static str {
    match level {
        JsConsoleLevel::Log => "",
        JsConsoleLevel::Info => "[info] ",
        JsConsoleLevel::Warn => "[warn] ",
        JsConsoleLevel::Error => "[error] ",
        JsConsoleLevel::Debug => "[debug] ",
    }
}

fn usage(code: i32) -> ! {
    eprintln!("usage: jawn-web-console [--url URL] [--runtime NAME]");
    std::process::exit(code);
}

/// Catch Ctrl+C so a pty session is never killed by an interrupt: the handler
/// only sets a flag, and the prompt loop or the eval watcher acts on it.
#[cfg(unix)]
fn install_sigint_handler() {
    extern "C" fn on_sigint(_signal: libc::c_int) {
        INTERRUPTED.store(true, Ordering::SeqCst);
    }
    let handler: extern "C" fn(libc::c_int) = on_sigint;
    unsafe {
        libc::signal(libc::SIGINT, handler as libc::sighandler_t);
    }
}

#[cfg(not(unix))]
fn install_sigint_handler() {}

enum ReadEvent {
    Line(String),
    Close,
}

/// True when stdin is a terminal (a pty session rather than a pipe).
fn stdin_is_tty() -> bool {
    #[cfg(unix)]
    {
        unsafe { libc::isatty(0) != 0 }
    }
    #[cfg(not(unix))]
    {
        false
    }
}

/// Read stdin on its own thread so the prompt loop can notice Ctrl+C while a
/// line wait is idle. On a tty, a read that returns bytes without a newline is
/// the canonical-pty result of Ctrl+D after typed text, so it closes the
/// session the same way as EOF on an empty line; a pipe keeps buffering until
/// its newline or EOF.
fn spawn_input_reader() -> mpsc::Receiver<ReadEvent> {
    let (sender, receiver) = mpsc::channel();
    let tty = stdin_is_tty();
    thread::spawn(move || {
        let stdin = io::stdin();
        let mut input = stdin.lock();
        let mut pending: Vec<u8> = Vec::new();
        loop {
            let mut chunk = [0u8; 4096];
            match input.read(&mut chunk) {
                Ok(0) => {
                    if !pending.is_empty() {
                        let text = String::from_utf8_lossy(&pending).into_owned();
                        let _ = sender.send(ReadEvent::Line(text));
                    }
                    let _ = sender.send(ReadEvent::Close);
                    return;
                }
                Ok(read) => {
                    pending.extend_from_slice(&chunk[..read]);
                    while let Some(pos) = pending.iter().position(|&byte| byte == b'\n') {
                        let line: Vec<u8> = pending.drain(..=pos).collect();
                        let text = String::from_utf8_lossy(&line).into_owned();
                        if sender.send(ReadEvent::Line(text)).is_err() {
                            return;
                        }
                    }
                    if tty && !pending.is_empty() {
                        let _ = sender.send(ReadEvent::Close);
                        return;
                    }
                }
                Err(ref error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => {
                    let _ = sender.send(ReadEvent::Close);
                    return;
                }
            }
        }
    });
    receiver
}

/// While an eval runs, keep handing SIGINT to the runtime's interrupt handle.
fn spawn_interrupt_watcher(handle: Option<Arc<AtomicBool>>) {
    thread::spawn(move || loop {
        if INTERRUPTED.load(Ordering::SeqCst) && EVALUATING.load(Ordering::SeqCst) {
            if let Some(handle) = &handle {
                handle.store(true, Ordering::SeqCst);
            }
        }
        thread::sleep(Duration::from_millis(5));
    });
}

/// Drop terminal key escape sequences a canonical pty leaves in an input line
/// (arrow and function keys), so a pasted or keyed escape never reaches the
/// evaluator; `:quit`/`:reset` still match after stripping.
fn strip_terminal_keys(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    let mut chars = line.chars().peekable();
    while let Some(ch) = chars.next() {
        match ch {
            '\x1b' => match chars.peek().copied() {
                Some('[') | Some('O') => {
                    chars.next();
                    for next in chars.by_ref() {
                        if ('@'..='~').contains(&next) {
                            break;
                        }
                    }
                }
                Some(_) => {
                    chars.next();
                }
                None => {}
            },
            '\x03' => out.clear(),
            c if (c as u32) < 0x20 && c != '\t' => {}
            c => out.push(c),
        }
    }
    out
}

fn main() {
    let mut url = "https://jawnos.test/console".to_string();
    let mut requested: Option<String> = None;
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut index = 0;
    while index < args.len() {
        match args[index].as_str() {
            "--url" => {
                index += 1;
                url = match args.get(index) {
                    Some(value) => value.clone(),
                    None => usage(2),
                };
            }
            "--runtime" => {
                index += 1;
                requested = match args.get(index) {
                    Some(value) => Some(value.clone()),
                    None => usage(2),
                };
            }
            "--help" | "-h" => usage(0),
            other => {
                eprintln!("jawn-web-console: unknown argument {other}");
                usage(2);
            }
        }
        index += 1;
    }
    let policy = PagePolicy::first_party();
    if !policy.allows_console_for(&url) {
        eprintln!("jawn-web-console: the JS console is refused for {url}");
        std::process::exit(1);
    }
    let mut runtime = match select_runtime(requested.as_deref()) {
        Ok(runtime) => runtime,
        Err(error) => {
            eprintln!("jawn-web-console: {error}");
            std::process::exit(1);
        }
    };
    install_sigint_handler();
    let interrupt_handle = runtime.interrupt_handle();
    spawn_interrupt_watcher(interrupt_handle);
    let mut console = Console::new();
    let lines = spawn_input_reader();
    let mut out = io::stdout();
    loop {
        let _ = write!(
            out,
            "{}",
            if console.is_continuing() { "... " } else { "jawnjs> " }
        );
        let _ = out.flush();
        let line = loop {
            if INTERRUPTED.swap(false, Ordering::SeqCst) {
                // Ctrl+C at the prompt: drop the pending line and redraw.
                console.reset();
                let _ = writeln!(out);
                break None;
            }
            match lines.recv_timeout(Duration::from_millis(20)) {
                Ok(ReadEvent::Line(line)) => break Some(line),
                Ok(ReadEvent::Close) => return,
                Err(RecvTimeoutError::Timeout) => continue,
                Err(RecvTimeoutError::Disconnected) => return,
            }
        };
        let Some(line) = line else { continue };
        let raw = line.trim_end_matches(&['\r', '\n'][..]);
        let line = strip_terminal_keys(raw);
        if !console.is_continuing() {
            match line.trim() {
                ":quit" | ":q" | ":exit" => return,
                ":reset" => {
                    console.reset();
                    continue;
                }
                _ => {}
            }
        }
        if INTERRUPTED.swap(false, Ordering::SeqCst) {
            console.reset();
            let _ = writeln!(out);
            continue;
        }
        EVALUATING.store(true, Ordering::SeqCst);
        let turn = console.evaluate(runtime.as_mut(), &line);
        EVALUATING.store(false, Ordering::SeqCst);
        let interrupted = INTERRUPTED.swap(false, Ordering::SeqCst);
        if interrupted {
            console.reset();
        }
        for entry in &turn.console {
            let _ = writeln!(out, "{}{}", level_prefix(entry.level), entry.text);
        }
        if turn.dropped > 0 {
            let _ = writeln!(out, "[{} console line(s) dropped]", turn.dropped);
        }
        if let Some(error) = &turn.error {
            let _ = writeln!(out, "Uncaught {error}");
        } else if let Some(value) = &turn.value {
            let _ = writeln!(out, "{value}");
        }
        if interrupted {
            let _ = writeln!(out);
        }
    }
}

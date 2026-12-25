//! A first-party JS console over the `jawn-web` runtime seam (A4.10.2).
//!
//!   jawn-web-console [--url URL] [--runtime NAME]
//!
//! Build: `cargo build --offline -p jawn-web --features jawnjs --bin jawn-web-console`
//! Reads a line at a time from stdin, evaluates it in one persistent runtime
//! gated by the first-party console policy, and prints console output and the
//! inspected result. `:quit` exits and `:reset` drops pending input.

use std::io::{self, BufRead, Write};

use jawn_web::{select_runtime, Console, JsConsoleLevel, PagePolicy};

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
    let mut console = Console::new();
    let stdin = io::stdin();
    let mut input = stdin.lock();
    let mut out = io::stdout();
    loop {
        let _ = write!(
            out,
            "{}",
            if console.is_continuing() { "... " } else { "jawn> " }
        );
        let _ = out.flush();
        let mut line = String::new();
        match input.read_line(&mut line) {
            Ok(0) => break,
            Ok(_) => {}
            Err(_) => break,
        }
        let line = line.trim_end_matches(&['\r', '\n'][..]);
        if !console.is_continuing() {
            match line.trim() {
                ":quit" | ":q" | ":exit" => break,
                ":reset" => {
                    console.reset();
                    continue;
                }
                _ => {}
            }
        }
        let turn = console.evaluate(runtime.as_mut(), line);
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
    }
}

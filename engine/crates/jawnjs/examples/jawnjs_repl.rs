//! A line-oriented REPL over `jawnjs::repl::Repl` (A4.10.1).
//!
//! Run: `cargo run --offline -p jawnjs --example jawnjs_repl`
//!
//! Reads one line at a time from stdin: an incomplete line keeps the `... `
//! continuation prompt, a completed line prints any console output and the
//! inspected completion value, and a failure prints its location. `:quit`
//! exits and `:reset` drops pending input.

use std::io::{self, BufRead, Write};

use jawnjs::repl::Repl;
use jawnjs::ConsoleLevel;

fn level_prefix(level: ConsoleLevel) -> &'static str {
    match level {
        ConsoleLevel::Log => "",
        ConsoleLevel::Info => "[info] ",
        ConsoleLevel::Warn => "[warn] ",
        ConsoleLevel::Error => "[error] ",
        ConsoleLevel::Debug => "[debug] ",
    }
}

fn main() {
    let stdin = io::stdin();
    let mut input = stdin.lock();
    let mut out = io::stdout();
    let mut repl = Repl::new();
    loop {
        let _ = write!(
            out,
            "{}",
            if repl.is_continuing() { "... " } else { "jawnjs> " }
        );
        let _ = out.flush();
        let mut line = String::new();
        match input.read_line(&mut line) {
            Ok(0) => break,
            Ok(_) => {}
            Err(_) => break,
        }
        let line = line.trim_end_matches(&['\r', '\n'][..]);
        if !repl.is_continuing() {
            match line.trim() {
                ":quit" | ":q" | ":exit" => break,
                ":reset" => {
                    repl.reset();
                    continue;
                }
                _ => {}
            }
        }
        let turn = repl.evaluate(line);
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

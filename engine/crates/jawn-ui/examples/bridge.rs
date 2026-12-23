//! A live one-line session over stdin/stdout.
//!
//! Build/run:
//!   cargo run --offline -p jawn-ui --example bridge
//!
//! A Manager-side helper or test harness writes one protocol line per line on
//! stdin (`hello`, `state`) and reads the engine's `hello`, `ack` and `action`
//! lines on stdout.

use std::io;

use jawn_ui::{Bridge, Host};

fn main() -> io::Result<()> {
    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut bridge = Bridge::new(stdin.lock(), stdout.lock());
    let mut host = Host::new(480, 320);
    bridge.greet("engine")?;
    let handled = bridge.serve(&mut host)?;
    eprintln!("bridge: handled {handled} message(s)");
    Ok(())
}

//! The `jawnql` binary: runs one admin command and exits with its status.

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    std::process::exit(jawnql_cli::main_entry(&args));
}

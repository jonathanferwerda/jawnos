//! The Android content-process guest binary (A8.2).
//!
//! The app stages this binary as `libjawn_web_host.so` in its native library
//! directory; `AndroidContentHost` spawns it with the same
//! `--content-process --ipc-stdio --site ORIGIN --profile android --sandbox
//! NAME ...` arguments the desktop content process takes, and this binary
//! applies the sandbox limits and serves one page window over stdin/stdout
//! (`jawn_web::run_content_process_stdio`).
//!
//! Exit codes: 0 clean shutdown, 1 session/IPC failure, 2 bad arguments,
//! 3 the sandbox refused to apply (fail closed, never run unsandboxed).

use std::io::Write;

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let config = match jawn_web::parse_content_process_args(&args) {
        Ok(Some(config)) => config,
        Ok(None) => {
            eprintln!("jawn-web-content: expected --content-process --ipc-stdio ...");
            std::process::exit(2);
        }
        Err(error) => {
            eprintln!("jawn-web-content: {error}");
            std::process::exit(2);
        }
    };
    if let Err(error) = config.enforce_sandbox() {
        eprintln!("jawn-web-content: sandbox: {error}");
        std::process::exit(3);
    }
    match jawn_web::run_content_process_stdio(&config) {
        Ok(_) => {
            let _ = std::io::stdout().flush();
        }
        Err(error) => {
            eprintln!("jawn-web-content: {error}");
            std::process::exit(1);
        }
    }
}

//! The JawnOS Remote Agent launcher.
//!
//! A customer with no JawnOS of their own runs this. It asks for the short
//! invite code the operator read out, asks the House for the switch room and
//! one-use pass behind that code, and starts `remote-agent` with them. The
//! agent's own consent window is the customer's approval; this program never
//! captures a screen, never stores the pass, and prints nothing secret.
//!
//! Usage:
//!   jawnos-remote-launcher                         (prompts for house and code)
//!   jawnos-remote-launcher --code 4QZ2M8XK --house house.example.com
//!   jawnos-remote-launcher --code … --house … --agent <path> --insecure --dry-run
//!
//! Diagnostics go to stderr and never carry the pass or the granted URL.

use std::io::{self, Write};
use std::process::Command;

use jawnos_remote_launcher::{agent_args, build_invite_url, describe_invite, normalize_code, parse_invite};

struct Options {
    house: Option<String>,
    code: Option<String>,
    agent: Option<String>,
    insecure: bool,
    dry_run: bool,
    help: bool,
}

fn parse_args() -> Options {
    let mut opts = Options {
        house: None,
        code: None,
        agent: None,
        insecure: false,
        dry_run: false,
        help: false,
    };
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--house" | "-h" => opts.house = args.next(),
            "--code" | "-c" => opts.code = args.next(),
            "--agent" => opts.agent = args.next(),
            // Test-only: accept the House's self-signed certificate during a
            // trial. Never the default; a real certificate the customer's
            // machine trusts is the supported path.
            "--insecure" => opts.insecure = true,
            // Resolve and print what would happen without starting the agent.
            "--dry-run" => opts.dry_run = true,
            "--help" | "-?" => opts.help = true,
            _ => {}
        }
    }
    opts
}

fn usage() {
    eprintln!(
        "JawnOS Remote Agent launcher\n\
         \n\
         Start the agent with an invite code from the House:\n\
         \x20 jawnos-remote-launcher --code <CODE> --house <address>\n\
         \n\
         Options:\n\
         \x20 --code <CODE>     the eight-character invite code (prompted if absent)\n\
         \x20 --house <address> the House that issued the code (prompted if absent)\n\
         \x20 --agent <path>    the remote-agent executable (default: beside this program)\n\
         \x20 --insecure        accept the House's certificate without checking it (tests only)\n\
         \x20 --dry-run         fetch and validate the code but do not start the agent\n\
         \x20 --help            this text"
    );
}

fn prompt(label: &str) -> Option<String> {
    eprint!("{label}");
    io::stderr().flush().ok();
    let mut line = String::new();
    match io::stdin().read_line(&mut line) {
        Ok(0) => None,
        Ok(_) => Some(line.trim().to_string()),
        Err(_) => None,
    }
}

fn default_agent_path() -> String {
    // The installer puts remote-agent beside the launcher. On Windows the file
    // carries .exe; elsewhere the test build does not.
    let exe_dir = std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(|d| d.to_path_buf()));
    let name = if cfg!(windows) {
        "remote-agent.exe"
    } else {
        "remote-agent"
    };
    match exe_dir {
        Some(dir) => dir.join(name).to_string_lossy().into_owned(),
        None => name.to_string(),
    }
}

fn main() {
    let opts = parse_args();
    if opts.help {
        usage();
        return;
    }

    let house = match opts.house.or_else(|| prompt("House address (for example house.example.com): ")) {
        Some(h) if !h.trim().is_empty() => h,
        _ => {
            eprintln!("error: enter the house address the code came from.");
            std::process::exit(2);
        }
    };
    let raw_code = match opts.code.or_else(|| prompt("Invite code: ")) {
        Some(c) if !c.trim().is_empty() => c,
        _ => {
            eprintln!("error: enter the invite code the operator gave you.");
            std::process::exit(2);
        }
    };
    let code = normalize_code(&raw_code);
    let url = match build_invite_url(&house, &code) {
        Ok(u) => u,
        Err(e) => {
            eprintln!("error: {e}");
            std::process::exit(2);
        }
    };

    eprintln!("Contacting the house for invite {code} …");
    let body = match jawnos_remote_launcher::http::get_json(&url, opts.insecure, 30) {
        Ok(b) => b,
        Err(e) => {
            eprintln!("error: {e}");
            eprintln!("Check the house address and that the House is online, then try again.");
            std::process::exit(1);
        }
    };

    let invite = match parse_invite(&body) {
        Ok(i) => i,
        Err(e) => {
            // A used or expired code is the common case; say it plainly without
            // echoing the reply body, which on success would carry the pass.
            eprintln!("error: {e}");
            eprintln!("If the code has expired or was already used, ask the operator for a new one.");
            std::process::exit(1);
        }
    };
    // The code is spent now; a secret-free line is the most this logs.
    eprintln!("{}", describe_invite(&invite));

    if opts.dry_run {
        eprintln!("dry run: not starting the agent.");
        return;
    }

    let agent = opts.agent.unwrap_or_else(default_agent_path);
    let args = agent_args(&invite);
    eprintln!("Starting the remote agent. Approve its consent window to begin.");
    // The pass rides the agent's own command line, not this log. On Windows a
    // console child inherits this window; the agent's consent UI is the prompt.
    let status = Command::new(&agent).args(&args).status();
    match status {
        Ok(s) if s.success() => {}
        Ok(s) => {
            eprintln!("the remote agent exited with {s}");
            std::process::exit(3);
        }
        Err(e) => {
            eprintln!("error: could not start the remote agent at {agent}: {e}");
            eprintln!("If it is not installed beside the launcher, pass --agent <path>.");
            std::process::exit(3);
    	    }
    	}
    }

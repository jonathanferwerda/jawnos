//! `jawn_web_atspi` - run or probe the live A9.1 AT-SPI bridge over the session bus.
//!
//!   jawn_web_atspi serve [--html FILE] [--seconds N] [--embed]
//!   jawn_web_atspi probe [--app BUS_NAME] [--match TEXT]
//!
//! `serve` connects to the session bus, resolves the accessibility bus through
//! `org.a11y.Bus`, embeds the page's accessible tree in the AT-SPI registry
//! (`org.a11y.atspi.Socket.Embed`) and answers Accessible/Action/Component/Text
//! calls until `--seconds` elapse (or forever without it). `probe` is a small
//! client: it checks the registry for the app, walks roles, names and states,
//! and activates/focuses a control.

#[cfg(not(unix))]
fn main() {
    eprintln!("jawn_web_atspi: the live AT-SPI bridge needs a unix session bus");
    std::process::exit(2);
}

#[cfg(unix)]
fn main() -> std::process::ExitCode {
    match run() {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("jawn_web_atspi: {error}");
            std::process::ExitCode::FAILURE
        }
    }
}

#[cfg(unix)]
const DEFAULT_HTML: &str = "<!doctype html><html><head><title>jawn-atspi</title></head><body>\
<main><h1>JawnOS AT-SPI</h1>\
<label for=\"name\">Name</label><input id=\"name\" aria-label=\"Name\">\
<button id=\"go\">Go</button></main></body></html>";

#[cfg(unix)]
const ROOT_PATH: &str = "/org/a11y/atspi/accessible/root";

#[cfg(unix)]
fn print_usage() {
    println!(
        "usage: jawn_web_atspi serve [--html FILE] [--seconds N] [--embed]\n\
         \x20      jawn_web_atspi probe [--app BUS_NAME] [--match TEXT]"
    );
}

#[cfg(unix)]
fn run() -> Result<(), String> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mode = args.first().map(String::as_str).unwrap_or("");
    let mut html_file: Option<String> = None;
    let mut seconds: Option<f32> = None;
    let mut embed = false;
    let mut app: Option<String> = None;
    let mut name_match: Option<String> = None;
    let mut index = 1usize;
    while index < args.len() {
        match args[index].as_str() {
            "--html" => {
                index += 1;
                html_file = args.get(index).cloned();
            }
            "--seconds" => {
                index += 1;
                seconds = args.get(index).and_then(|value| value.parse().ok());
            }
            "--embed" => embed = true,
            "--app" => {
                index += 1;
                app = args.get(index).cloned();
            }
            "--match" => {
                index += 1;
                name_match = args.get(index).cloned();
            }
            "--help" | "-h" => {
                print_usage();
                return Ok(());
            }
            other => return Err(format!("unknown option {other} (try --help)")),
        }
        index += 1;
    }
    match mode {
        "serve" => serve(html_file, seconds, embed),
        "probe" => probe(app, name_match),
        _ => {
            print_usage();
            Err("expected a mode: serve or probe".to_string())
        }
    }
}

#[cfg(unix)]
fn serve(html_file: Option<String>, seconds: Option<f32>, embed: bool) -> Result<(), String> {
    use std::cell::RefCell;
    use std::io::Write;
    use std::time::Duration;

    use jawn_web::{build_accessibility_tree, connect_atspi_bus, serve_with_actions, AtspiBridge, DbusValue, Dom};

    let html = match html_file.as_deref() {
        Some(path) => std::fs::read_to_string(path).map_err(|error| format!("read {path}: {error}"))?,
        None => DEFAULT_HTML.to_string(),
    };
    let dom = Dom::parse(&html);
    let tree = build_accessibility_tree(&dom);
    let walker = tree.atspi_walker();
    let entry_count = walker.entries().len();
    let (mut connection, bus_name) = connect_atspi_bus()?;
    let bridge = AtspiBridge::new(walker.clone()).with_bus_name(bus_name.clone());
    if embed {
        let plug = DbusValue::Struct(vec![
            DbusValue::Str(bus_name.clone()),
            DbusValue::ObjPath(ROOT_PATH.to_string()),
        ]);
        connection.call(
            "org.a11y.atspi.Registry",
            ROOT_PATH,
            "org.a11y.atspi.Socket",
            "Embed",
            "(so)",
            &[plug],
        )?;
    }
    println!("ready bus={bus_name} embedded={embed} entries={entry_count}");
    let _ = std::io::stdout().flush();

    if let Some(seconds) = seconds {
        let seconds = seconds.max(0.0);
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_secs_f32(seconds));
            println!("done after {seconds}s");
            let _ = std::io::stdout().flush();
            std::process::exit(0);
        });
    }

    let state = RefCell::new((dom, walker));
    let mut on_activate = |handle: usize| -> bool {
        let mut state = state.borrow_mut();
        let (dom, walker) = &mut *state;
        let ok = walker.activate(dom, handle);
        println!("event activated handle={handle} ok={ok}");
        let _ = std::io::stdout().flush();
        ok
    };
    let mut on_focus = |handle: usize| -> bool {
        let mut state = state.borrow_mut();
        let (dom, walker) = &mut *state;
        let ok = walker.focus(dom, handle);
        println!("event focused handle={handle} ok={ok}");
        let _ = std::io::stdout().flush();
        ok
    };
    serve_with_actions(&mut connection, &bridge, &mut on_activate, &mut on_focus, 0)
        .map(|_| ())
        .map_err(|error| format!("serve ended: {error}"))
}

#[cfg(unix)]
fn probe(app: Option<String>, name_match: Option<String>) -> Result<(), String> {
    use jawn_web::{connect_atspi_bus, DbusValue};

    let (mut connection, _) = connect_atspi_bus()?;
    let mut lines: Vec<String> = Vec::new();
    let mut targets: Vec<(String, String)> = Vec::new();

    let registry_children = connection.call(
        "org.a11y.atspi.Registry",
        ROOT_PATH,
        "org.a11y.atspi.Accessible",
        "GetChildren",
        "",
        &[],
    );
    let refs = match &registry_children {
        Ok(reply) => refs_from_body(&reply.body).unwrap_or_default(),
        Err(_) => Vec::new(),
    };
    lines.push(format!("registry_apps={}", refs.len()));
    if let Some(bus) = &app {
        let listed = refs.iter().any(|(ref_bus, _)| ref_bus == bus);
        lines.push(format!("registry_contains_app={listed} bus={bus}"));
        targets.push((bus.clone(), ROOT_PATH.to_string()));
    } else {
        for (bus, path) in &refs {
            let name = app_call(&mut connection, bus, path, "org.a11y.atspi.Accessible", "GetName", "", &[])
                .map(|reply| string_from(&reply.body))
                .unwrap_or_default();
            let role = app_call(&mut connection, bus, path, "org.a11y.atspi.Accessible", "GetRoleName", "", &[])
                .map(|reply| string_from(&reply.body))
                .unwrap_or_default();
            lines.push(format!("app bus={bus} role={role:?} name={name:?}"));
            let matched = match &name_match {
                Some(needle) => name.contains(needle.as_str()),
                None => false,
            };
            if matched {
                targets.push((bus.clone(), path.clone()));
            }
        }
    }
    if targets.is_empty() {
        for line in &lines {
            println!("{line}");
        }
        return Err("no matching application on the accessibility bus".to_string());
    }

    let mut activated = 0usize;
    let mut focused = 0usize;
    for (bus, root) in &targets {
        lines.push(format!("--- app {bus} ---"));
        walk_node(
            &mut connection,
            bus,
            root,
            0,
            &mut lines,
            &mut activated,
            &mut focused,
        )?;
    }
    for line in &lines {
        println!("{line}");
    }
    println!("summary activated={activated} focused={focused}");
    Ok(())
}

#[cfg(unix)]
fn refs_from_body(body: &[jawn_web::DbusValue]) -> Result<Vec<(String, String)>, String> {
    use jawn_web::DbusValue;
    let Some(DbusValue::Array(items)) = body.first() else {
        return Err("expected an array of object references".to_string());
    };
    let mut refs = Vec::new();
    for item in items {
        if let DbusValue::Struct(parts) = item {
            if let (Some(DbusValue::Str(bus)), Some(DbusValue::ObjPath(path))) =
                (parts.first(), parts.get(1))
            {
                refs.push((bus.clone(), path.clone()));
            }
        }
    }
    Ok(refs)
}

#[cfg(unix)]
fn app_call(
    connection: &mut jawn_web::BusConnection,
    bus: &str,
    path: &str,
    interface: &str,
    member: &str,
    signature: &str,
    body: &[jawn_web::DbusValue],
) -> Result<jawn_web::DbusMessage, String> {
    connection.call(bus, path, interface, member, signature, body)
}

#[cfg(unix)]
fn string_from(body: &[jawn_web::DbusValue]) -> String {
    use jawn_web::DbusValue;
    match body.first() {
        Some(DbusValue::Str(text)) => text.clone(),
        _ => String::new(),
    }
}

#[cfg(unix)]
fn state_words(reply: &jawn_web::DbusMessage) -> Vec<u32> {
    use jawn_web::DbusValue;
    match reply.body.first() {
        Some(DbusValue::Array(words)) => words
            .iter()
            .filter_map(|word| match word {
                DbusValue::Uint32(value) => Some(*value),
                _ => None,
            })
            .collect(),
        _ => Vec::new(),
    }
}

#[cfg(unix)]
fn walk_node(
    connection: &mut jawn_web::BusConnection,
    bus: &str,
    path: &str,
    depth: usize,
    out: &mut Vec<String>,
    activated: &mut usize,
    focused: &mut usize,
) -> Result<(), String> {
    use jawn_web::DbusValue;
    const MAX_DEPTH: usize = 5;
    if depth > MAX_DEPTH {
        return Ok(());
    }
    let indent = "  ".repeat(depth);
    let role = string_from(
        &app_call(connection, bus, path, "org.a11y.atspi.Accessible", "GetRoleName", "", &[])?.body,
    );
    let name = string_from(
        &app_call(connection, bus, path, "org.a11y.atspi.Accessible", "GetName", "", &[])?.body,
    );
    let state_reply = app_call(connection, bus, path, "org.a11y.atspi.Accessible", "GetState", "", &[])?;
    let words = state_words(&state_reply);
    let word0 = words.first().copied().unwrap_or(0);
    let word1 = words.get(1).copied().unwrap_or(0);
    out.push(format!(
        "{indent}node path={path} role={role:?} name={name:?} state=0x{word0:08x}/0x{word1:08x}"
    ));

    let actions = app_call(connection, bus, path, "org.a11y.atspi.Action", "GetNActions", "", &[])
        .ok()
        .and_then(|reply| match reply.body.first() {
            Some(DbusValue::Int32(count)) => Some(*count),
            _ => None,
        })
        .unwrap_or(0);
    if actions > 0 {
        if let Ok(reply) = app_call(
            connection,
            bus,
            path,
            "org.a11y.atspi.Action",
            "DoAction",
            "i",
            &[DbusValue::Int32(0)],
        ) {
            let ok = matches!(reply.body.first(), Some(DbusValue::Bool(true)));
            if ok {
                *activated += 1;
            }
            out.push(format!(
                "{indent}action role={role:?} name={name:?} do_action={ok}"
            ));
        }
    }
    // AT-SPI StateType FOCUSABLE is bit 11 of the first state word.
    let focusable = word0 & (1 << 11) != 0;
    if focusable {
        if let Ok(reply) = app_call(
            connection,
            bus,
            path,
            "org.a11y.atspi.Component",
            "GrabFocus",
            "",
            &[],
        ) {
            let ok = matches!(reply.body.first(), Some(DbusValue::Bool(true)));
            if ok {
                *focused += 1;
            }
            out.push(format!(
                "{indent}focus role={role:?} name={name:?} grab_focus={ok}"
            ));
        }
    }
    let children = app_call(connection, bus, path, "org.a11y.atspi.Accessible", "GetChildren", "", &[])?;
    for (child_bus, child_path) in refs_from_body(&children.body)? {
        walk_node(
            connection,
            &child_bus,
            &child_path,
            depth + 1,
            out,
            activated,
            focused,
        )?;
    }
    Ok(())
}

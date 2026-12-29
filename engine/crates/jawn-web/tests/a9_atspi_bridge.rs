// tests-for: engine/crates/jawn-web-a11y/src/atspi_bridge.rs engine/crates/jawn-web/tests/a9_atspi_bridge.rs
// covers:    A9.1 live AT-SPI bridge: the AT-SPI object tree answers
//            (children, role, name, state, action, properties), D-Bus address
//            parsing, and the EXTERNAL auth handshake + serve loop against a
//            scripted bus socket.

use jawn_web::{
    build_accessibility_tree, parse_unix_path, AtspiBridge, DbusValue, Dom,
};

fn bridge_for(html: &str) -> AtspiBridge {
    let dom = Dom::parse(html);
    let tree = build_accessibility_tree(&dom);
    AtspiBridge::new(tree.atspi_walker()).with_bus_name(":1.42")
}

#[test]
fn bridge_answers_children_role_name_state_and_action() {
    let bridge = bridge_for(
        "<html><body><main><button id=\"go\">Go</button>\
         <input id=\"name\" aria-label=\"Your name\"></main></body></html>",
    );
    let root = "/org/a11y/atspi/accessible/root";
    let children = bridge
        .answer_call(root, "org.a11y.atspi.Accessible", "GetChildren", &[])
        .expect("root children");
    assert_eq!(children.signature, "a(so)");
    let DbusValue::Array(items) = &children.body[0] else {
        panic!("children body was not an array: {:?}", children.body);
    };
    assert!(!items.is_empty(), "the root has children");
    let first_path = match &items[0] {
        DbusValue::Struct(parts) => match &parts[1] {
            DbusValue::ObjPath(path) => path.clone(),
            other => panic!("child ref was not an object path: {other:?}"),
        },
        other => panic!("child ref was not a struct: {other:?}"),
    };

    let role = bridge
        .answer_call(&first_path, "org.a11y.atspi.Accessible", "GetRole", &[])
        .unwrap();
    assert_eq!(role.signature, "u");
    assert!(matches!(role.body.as_slice(), [DbusValue::Uint32(_)]));
    let name = bridge
        .answer_call(&first_path, "org.a11y.atspi.Accessible", "GetName", &[])
        .unwrap();
    assert_eq!(name.signature, "s");
    let state = bridge
        .answer_call(&first_path, "org.a11y.atspi.Accessible", "GetState", &[])
        .unwrap();
    assert_eq!(state.signature, "au");
    let DbusValue::Array(words) = &state.body[0] else {
        panic!("state body was not an array");
    };
    assert_eq!(words.len(), 2, "a two-word AT-SPI state mask");

    let walker = bridge.walker();
    let button_handle = walker
        .entries()
        .iter()
        .find(|entry| entry.role.atspi_role_name() == "push button")
        .expect("the button is in the accessibility tree")
        .handle;
    let button_path = bridge.object_path(button_handle);
    let actions = bridge
        .answer_call(&button_path, "org.a11y.atspi.Action", "GetActions", &[])
        .unwrap();
    assert_eq!(actions.signature, "a(sss)");
    let reply = bridge
        .answer_call(
            &button_path,
            "org.a11y.atspi.Action",
            "DoAction",
            &[DbusValue::Int32(0)],
        )
        .unwrap();
    assert_eq!(reply.body, vec![DbusValue::Bool(true)]);
    assert_eq!(reply.activate, Some(button_handle));
    let focus_reply = bridge
        .answer_call(&button_path, "org.a11y.atspi.Component", "GrabFocus", &[])
        .unwrap();
    assert_eq!(focus_reply.body, vec![DbusValue::Bool(true)]);
    assert_eq!(focus_reply.focus, Some(button_handle));

    let prop = bridge
        .answer_call(
            &button_path,
            "org.freedesktop.DBus.Properties",
            "Get",
            &[
                DbusValue::Str("org.a11y.atspi.Accessible".to_string()),
                DbusValue::Str("Name".to_string()),
            ],
        )
        .unwrap();
    assert_eq!(prop.signature, "v");

    assert!(
        bridge
            .answer_call(
                "/org/a11y/atspi/accessible/9999",
                "org.a11y.atspi.Accessible",
                "GetName",
                &[]
            )
            .is_err(),
        "an unknown object is an error"
    );
    assert!(
        bridge
            .answer_call(
                &button_path,
                "org.a11y.atspi.Accessible",
                "NoSuchMethod",
                &[]
            )
            .is_err(),
        "an unknown method is an error"
    );
}

#[test]
fn address_parsing_accepts_path_and_rejects_abstract() {
    assert_eq!(
        parse_unix_path("unix:path=/run/user/1000/bus,guid=abc").unwrap(),
        "/run/user/1000/bus"
    );
    assert_eq!(
        parse_unix_path("unix:path=/tmp/d%20bus").unwrap(),
        "/tmp/d bus"
    );
    assert!(parse_unix_path("unix:abstract=/tmp/x").is_err());
    assert!(parse_unix_path("tcp:host=localhost,port=1").is_err());
}

#[cfg(unix)]
mod socket_tests {
    use super::*;
    use std::io::{Read, Write};
    use std::os::unix::net::{UnixListener, UnixStream};
    use std::thread;

    use jawn_web::{serve_with_actions, BusConnection, DbusMessage, MESSAGE_METHOD_CALL, MESSAGE_METHOD_RETURN};

    fn read_line(stream: &mut UnixStream) -> String {
        let mut line = Vec::new();
        let mut byte = [0u8; 1];
        loop {
            stream.read_exact(&mut byte).unwrap();
            if byte[0] == b'\n' {
                break;
            }
            line.push(byte[0]);
        }
        String::from_utf8(line).unwrap()
    }

    fn read_message_raw(stream: &mut UnixStream) -> DbusMessage {
        let mut head = [0u8; 16];
        stream.read_exact(&mut head).unwrap();
        let body_len = u32::from_le_bytes([head[4], head[5], head[6], head[7]]) as usize;
        let fields_len = u32::from_le_bytes([head[12], head[13], head[14], head[15]]) as usize;
        let mut body_start = 16 + fields_len;
        while body_start % 8 != 0 {
            body_start += 1;
        }
        let total = body_start + body_len;
        let mut buf = vec![0u8; total];
        buf[..16].copy_from_slice(&head);
        stream.read_exact(&mut buf[16..]).unwrap();
        DbusMessage::from_bytes(&buf).unwrap()
    }

    fn send_message(stream: &mut UnixStream, message: &DbusMessage) {
        stream.write_all(&message.to_bytes().unwrap()).unwrap();
        stream.flush().unwrap();
    }

    #[test]
    fn handshake_and_serve_over_a_scripted_bus_socket() {
        let bridge = bridge_for("<html><body><button id=\"go\">Go</button></body></html>");
        let button_handle = bridge
            .walker()
            .entries()
            .iter()
            .find(|entry| entry.role.atspi_role_name() == "push button")
            .expect("button")
            .handle;
        let button_path = bridge.object_path(button_handle);

        let dir = std::env::temp_dir().join(format!("jawn-atspi-bus-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let sock = dir.join("bus");
        let path = sock.to_string_lossy().to_string();
        let listener = UnixListener::bind(&sock).unwrap();
        let server = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut nul = [0u8; 1];
            stream.read_exact(&mut nul).unwrap();
            assert_eq!(nul[0], 0, "the auth handshake starts with a NUL byte");
            let auth = read_line(&mut stream);
            assert!(auth.starts_with("AUTH EXTERNAL "), "{auth}");
            stream
                .write_all(b"OK 0123456789abcdef0123456789abcdef\r\n")
                .unwrap();
            assert_eq!(read_line(&mut stream).trim(), "BEGIN");

            let hello = read_message_raw(&mut stream);
            assert_eq!(hello.mtype, MESSAGE_METHOD_CALL);
            assert_eq!(hello.member.as_deref(), Some("Hello"));
            send_message(
                &mut stream,
                &DbusMessage::method_return(
                    1,
                    hello.serial,
                    None,
                    "s",
                    vec![DbusValue::Str(":1.7".to_string())],
                ),
            );

            let get_address = read_message_raw(&mut stream);
            assert_eq!(get_address.member.as_deref(), Some("GetAddress"));
            send_message(
                &mut stream,
                &DbusMessage::method_return(
                    2,
                    get_address.serial,
                    None,
                    "s",
                    vec![DbusValue::Str("unix:path=/tmp/ignored".to_string())],
                ),
            );

            // One inbound role query and one activation on the button.
            send_message(
                &mut stream,
                &DbusMessage::method_call(
                    3,
                    ":1.7",
                    "/org/a11y/atspi/accessible/root",
                    "org.a11y.atspi.Accessible",
                    "GetRole",
                    "",
                    Vec::new(),
                ),
            );
            let role_reply = read_message_raw(&mut stream);
            assert_eq!(role_reply.mtype, MESSAGE_METHOD_RETURN);
            assert_eq!(role_reply.reply_serial, Some(3));
            assert!(matches!(role_reply.body.as_slice(), [DbusValue::Uint32(_)]));

            send_message(
                &mut stream,
                &DbusMessage::method_call(
                    4,
                    ":1.7",
                    &button_path,
                    "org.a11y.atspi.Action",
                    "DoAction",
                    "i",
                    vec![DbusValue::Int32(0)],
                ),
            );
            let action_reply = read_message_raw(&mut stream);
            assert_eq!(action_reply.reply_serial, Some(4));
            assert_eq!(action_reply.body, vec![DbusValue::Bool(true)]);

            send_message(
                &mut stream,
                &DbusMessage::method_call(
                    5,
                    ":1.7",
                    &button_path,
                    "org.a11y.atspi.Component",
                    "GrabFocus",
                    "",
                    Vec::new(),
                ),
            );
            let focus_reply = read_message_raw(&mut stream);
            assert_eq!(focus_reply.reply_serial, Some(5));
            assert_eq!(focus_reply.body, vec![DbusValue::Bool(true)]);
        });

        let mut connection =
            BusConnection::connect_address(&format!("unix:path={path}")).unwrap();
        assert_eq!(connection.unique_name(), ":1.7");
        let address = connection
            .call(
                "org.a11y.Bus",
                "/org/a11y/bus",
                "org.a11y.Bus",
                "GetAddress",
                "",
                &[],
            )
            .unwrap();
        assert_eq!(
            address.body,
            vec![DbusValue::Str("unix:path=/tmp/ignored".to_string())]
        );

        let mut activated = Vec::new();
        let mut on_activate = |handle: usize| {
            activated.push(handle);
            true
        };
        let mut focused = Vec::new();
        let mut on_focus = |handle: usize| {
            focused.push(handle);
            true
        };
        let served = serve_with_actions(
            &mut connection,
            &bridge,
            &mut on_activate,
            &mut on_focus,
            3,
        )
        .unwrap();
        assert_eq!(served, 3);
        assert_eq!(activated, vec![button_handle]);
        assert_eq!(focused, vec![button_handle]);
        server.join().unwrap();
        let _ = std::fs::remove_dir_all(&dir);
    }
}

// tests-for: engine/crates/jawn-web-a11y/src/atspi_host.rs engine/crates/jawn-web/tests/a9_atspi_host.rs
// covers:    A9 host-side AT-SPI service (job 00000313): a host window's
//            accessibility tree is refreshed from the host loop, the service
//            answers AT-SPI calls from the latest snapshot, and a screen
//            reader's DoAction/GrabFocus is recorded as a HostA11yRequest for
//            the host loop, over a scripted session-bus socket.

#[cfg(unix)]
mod socket_tests {
    use std::io::{Read, Write};
    use std::os::unix::net::{UnixListener, UnixStream};
    use std::thread;

    use jawn_web::{
        build_accessibility_tree, serve_host, AtspiHost, BusConnection, DbusMessage, DbusValue,
        Dom, HostA11yRequest, MESSAGE_METHOD_CALL, MESSAGE_METHOD_RETURN,
    };

    fn host_for(html: &str) -> AtspiHost {
        let dom = Dom::parse(html);
        let tree = build_accessibility_tree(&dom);
        AtspiHost::new(tree.atspi_walker())
    }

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
    fn host_service_answers_from_the_latest_snapshot_and_records_requests() {
        let host = host_for(
            "<html><head><title>Host</title></head><body>\
             <main><h1>Host a11y</h1><button id=\"go\">Go</button>\
             <input id=\"n\" aria-label=\"Your name\"></main></body></html>",
        );
        let walker = host.snapshot();
        let button = walker
            .entries()
            .iter()
            .find(|entry| entry.role.atspi_role_name() == "push button")
            .expect("the button is in the host snapshot")
            .handle;
        let input = walker
            .entries()
            .iter()
            .find(|entry| entry.role.atspi_role_name() == "entry")
            .expect("the input is in the host snapshot")
            .handle;

        let dir = std::env::temp_dir().join(format!("jawn-atspi-host-{}", std::process::id()));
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
                    vec![DbusValue::Str(":1.9".to_string())],
                ),
            );

            // A role query on the root answers from the host's snapshot.
            send_message(
                &mut stream,
                &DbusMessage::method_call(
                    2,
                    ":1.9",
                    "/org/a11y/atspi/accessible/root",
                    "org.a11y.atspi.Accessible",
                    "GetRole",
                    "",
                    Vec::new(),
                ),
            );
            let role_reply = read_message_raw(&mut stream);
            assert_eq!(role_reply.mtype, MESSAGE_METHOD_RETURN);
            assert_eq!(role_reply.reply_serial, Some(2));
            assert!(matches!(role_reply.body.as_slice(), [DbusValue::Uint32(_)]));

            // Action.DoAction on the button and Component.GrabFocus on the input.
            send_message(
                &mut stream,
                &DbusMessage::method_call(
                    3,
                    ":1.9",
                    &format!("/org/a11y/atspi/accessible/{button}"),
                    "org.a11y.atspi.Action",
                    "DoAction",
                    "i",
                    vec![DbusValue::Int32(0)],
                ),
            );
            let action_reply = read_message_raw(&mut stream);
            assert_eq!(action_reply.reply_serial, Some(3));
            assert_eq!(action_reply.body, vec![DbusValue::Bool(true)]);

            send_message(
                &mut stream,
                &DbusMessage::method_call(
                    4,
                    ":1.9",
                    &format!("/org/a11y/atspi/accessible/{input}"),
                    "org.a11y.atspi.Component",
                    "GrabFocus",
                    "",
                    Vec::new(),
                ),
            );
            let focus_reply = read_message_raw(&mut stream);
            assert_eq!(focus_reply.reply_serial, Some(4));
            assert_eq!(focus_reply.body, vec![DbusValue::Bool(true)]);
        });

        let mut connection =
            BusConnection::connect_address(&format!("unix:path={path}")).unwrap();
        assert_eq!(connection.unique_name(), ":1.9");
        let served = serve_host(&mut connection, &host, ":1.9", 3).unwrap();
        assert_eq!(served, 3, "the service answered three AT-SPI calls");
        server.join().unwrap();

        assert_eq!(host.requests(), 2);
        assert_eq!(host.take_request(), Some(HostA11yRequest::Activate(button)));
        assert_eq!(host.take_request(), Some(HostA11yRequest::Focus(input)));
        assert_eq!(host.take_request(), None);

        // The host loop refreshes the snapshot: the next call answers from the
        // new page (the old handles are gone).
        let newer = Dom::parse("<html><body><p>only text</p></body></html>");
        let newer_tree = build_accessibility_tree(&newer);
        host.refresh(newer_tree.atspi_walker());
        assert_eq!(host.refreshes(), 2);
        assert!(!host.request_activate(button), "the old button handle is stale");
        assert_eq!(host.requests(), 2);

        let _ = std::fs::remove_dir_all(&dir);
    }
}

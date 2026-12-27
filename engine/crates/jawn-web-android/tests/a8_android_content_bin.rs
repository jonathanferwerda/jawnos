//! A8.2 content-process guest binary: `jawn-web-content` serves one page
//! window over the host's stdin/stdout IPC channel, the way the app's staged
//! `libjawn_web_host.so` guest is spawned by `AndroidContentHost`.

use std::io::{Read, Write};
use std::process::{Command, Stdio};

use jawn_web::{IpcChannel, IpcMessage, SiteKey};

struct ChildStream {
    input: std::process::ChildStdin,
    output: std::process::ChildStdout,
}

impl Read for ChildStream {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        self.output.read(buf)
    }
}

impl Write for ChildStream {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.input.write(buf)
    }

    fn flush(&mut self) -> std::io::Result<()> {
        self.input.flush()
    }
}

#[test]
fn content_guest_bin_refuses_a_missing_content_process_flag() {
    let output = Command::new(env!("CARGO_BIN_EXE_jawn-web-content"))
        .output()
        .expect("run jawn-web-content");
    assert_eq!(output.status.code(), Some(2));
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(stderr.contains("--content-process"), "{stderr}");
}

#[test]
fn content_guest_bin_handshakes_renders_and_shuts_down() {
    let site = SiteKey::new("https://example.test", "android");
    let mut child = Command::new(env!("CARGO_BIN_EXE_jawn-web-content"))
        .args([
            "--content-process",
            "--ipc-stdio",
            "--site",
            "https://example.test",
            "--profile",
            "android",
            "--sandbox",
            "untrusted",
            "--runtime",
            "jawnjs",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .spawn()
        .expect("spawn jawn-web-content");
    let input = child.stdin.take().expect("stdin");
    let output = child.stdout.take().expect("stdout");
    let mut channel = IpcChannel::new(ChildStream { input, output });
    let hello = channel.accept_handshake(&site, 1).expect("handshake");
    assert!(matches!(hello, IpcMessage::Hello { .. }));

    channel
        .send(&IpcMessage::Surface {
            window_id: 1,
            width: 2,
            height: 1,
            format: "rgb24".to_string(),
        })
        .expect("surface");
    assert!(matches!(
        channel.recv().expect("surface reply"),
        IpcMessage::Frame { window_id: 1, .. }
    ));
    channel
        .send(&IpcMessage::Navigate {
            window_id: 1,
            url: "https://example.test/page".to_string(),
            html: "<style>body{margin:0;background:#ff0000}</style><p>hi</p>".to_string(),
        })
        .expect("navigate");
    assert!(matches!(
        channel.recv().expect("navigate reply"),
        IpcMessage::Frame { window_id: 1, .. }
    ));
    channel
        .send(&IpcMessage::Capture { window_id: 1 })
        .expect("capture");
    match channel.recv().expect("capture reply") {
        IpcMessage::Pixels {
            window_id,
            width,
            height,
            format,
            data,
            ..
        } => {
            assert_eq!((window_id, width, height), (1, 2, 1));
            assert_eq!(format, "rgb24");
            assert!(!data.is_empty(), "the guest ships the rendered pixels");
        }
        other => panic!("expected pixels, got {}", other.type_name()),
    }
    channel
        .send(&IpcMessage::Shutdown {
            reason: "test done".to_string(),
        })
        .expect("shutdown");
    drop(channel);
    let status = child.wait().expect("wait guest");
    assert_eq!(status.code(), Some(0));
}

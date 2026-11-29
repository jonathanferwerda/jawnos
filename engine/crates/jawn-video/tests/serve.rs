//! Integration test for the `jawn-video --serve` control socket.
//!
//! Runs only with `--features serve` on a UNIX host. It spawns the real binary
//! on a socket in a temp directory, asks for `status`, checks the reply is
//! `ok:1`, asks it to `stop`, and tears the child down. Read and write timeouts
//! are bounded so a broken server fails the test rather than hanging it.

#![cfg(all(feature = "serve", unix))]

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

/// A spawned server plus its socket, cleaned up even if an assertion fails.
struct Server {
    child: Child,
    socket: PathBuf,
    directory: PathBuf,
}

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_file(&self.socket);
        let _ = std::fs::remove_dir_all(&self.directory);
    }
}

/// A directory and socket path unique to this test run.
fn temp_socket(label: &str) -> (PathBuf, PathBuf) {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|duration| duration.as_nanos())
        .unwrap_or(0);
    let directory = std::env::temp_dir().join(format!(
        "jawn-video-socket-{label}-{}-{nanos}",
        std::process::id()
    ));
    let socket = directory.join("video.sock");
    (directory, socket)
}

/// Wait for the server to bind, bounded by `timeout`.
fn wait_for_socket(server: &mut Server, timeout: Duration) -> bool {
    let deadline = Instant::now() + timeout;
    while Instant::now() < deadline {
        if server.socket.exists() {
            return true;
        }
        if let Ok(Some(status)) = server.child.try_wait() {
            panic!("jawn-video exited early with {status}");
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    false
}

/// Send one request and return the one reply line.
fn ask(reader: &mut BufReader<UnixStream>, writer: &mut UnixStream, request: &str) -> String {
    writer
        .write_all(request.as_bytes())
        .and_then(|_| writer.write_all(b"\n"))
        .and_then(|_| writer.flush())
        .expect("write a request");
    let mut line = String::new();
    reader.read_line(&mut line).expect("read one reply line");
    line
}

#[test]
fn the_control_socket_answers_status_and_stop() {
    let (directory, socket) = temp_socket("serve");
    let child = Command::new(env!("CARGO_BIN_EXE_jawn-video"))
        .arg("--serve")
        .arg("--socket")
        .arg(&socket)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn jawn-video --serve");
    let mut server = Server {
        child,
        socket: socket.clone(),
        directory,
    };

    assert!(
        wait_for_socket(&mut server, Duration::from_secs(5)),
        "the server did not bind {}",
        socket.display()
    );

    let stream = UnixStream::connect(&socket).expect("connect to the control socket");
    stream
        .set_read_timeout(Some(Duration::from_secs(2)))
        .expect("set a read timeout");
    stream
        .set_write_timeout(Some(Duration::from_secs(2)))
        .expect("set a write timeout");
    let mut writer = stream.try_clone().expect("clone the client stream");
    let mut reader = BufReader::new(stream);

    let status = ask(
        &mut reader,
        &mut writer,
        r#"{"cmd":"video","action":"status"}"#,
    );
    assert!(
        status.contains("\"ok\":1"),
        "status reply was not ok: {status:?}"
    );
    assert!(
        status.contains("\"running\":false"),
        "status before start must not be running: {status:?}"
    );

    let stopped = ask(
        &mut reader,
        &mut writer,
        r#"{"cmd":"video","action":"stop"}"#,
    );
    assert!(
        stopped.contains("\"ok\":1"),
        "stop reply was not ok: {stopped:?}"
    );
}

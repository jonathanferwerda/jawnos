//! Integration test for the `jawn-video --serve` control socket.
//!
//! Runs only with `--features serve` on a UNIX host. It spawns the real binary
//! on a socket in a temp directory, asks for `status`, checks the reply is
//! `ok:1`, asks it to `stop`, and tears the child down. Read and write timeouts
//! are bounded so a broken server fails the test rather than hanging it.

#![cfg(all(feature = "serve", unix))]

use std::io::{BufRead, BufReader, Read, Write};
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

/// Spawn the real binary on `socket`, silencing its output.
fn start_server(socket: &PathBuf, directory: PathBuf) -> Server {
    let child = Command::new(env!("CARGO_BIN_EXE_jawn-video"))
        .arg("--serve")
        .arg("--socket")
        .arg(socket)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn jawn-video --serve");
    Server {
        child,
        socket: socket.clone(),
        directory,
    }
}

/// One status request on a fresh connection, returning the reply line, or
/// `None` when nothing answers yet.
fn try_status_reply(socket: &PathBuf) -> Option<String> {
    let stream = UnixStream::connect(socket).ok()?;
    stream.set_read_timeout(Some(Duration::from_secs(2))).ok()?;
    stream.set_write_timeout(Some(Duration::from_secs(2))).ok()?;
    let mut writer = stream.try_clone().ok()?;
    let mut reader = BufReader::new(stream);
    writer
        .write_all(br#"{"cmd":"video","action":"status"}"#)
        .ok()?;
    writer.write_all(b"\n").ok()?;
    writer.flush().ok()?;
    let mut line = String::new();
    reader.read_line(&mut line).ok()?;
    Some(line)
}

/// One status request on a fresh connection, returning the reply line.
fn status_reply(socket: &PathBuf) -> String {
    try_status_reply(socket).expect("connect to the control socket and read a status reply")
}

/// Wait until a status request answers, for a socket path that already exists
/// as a stale file before the server binds its own socket there.
fn wait_for_status(socket: &PathBuf, timeout: Duration) -> String {
    let deadline = Instant::now() + timeout;
    loop {
        if let Some(reply) = try_status_reply(socket) {
            if reply.contains("\"ok\":1") {
                return reply;
            }
        }
        assert!(
            Instant::now() < deadline,
            "no status answer from {} within {timeout:?}",
            socket.display()
        );
        std::thread::sleep(Duration::from_millis(20));
    }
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
    let mut server = start_server(&socket, directory);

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
    assert!(
        status.contains(&format!("\"pid\":{}", server.child.id())),
        "status must report the serving process id: {status:?}"
    );
    assert!(
        status.contains("\"protocol\":1"),
        "status must report protocol 1: {status:?}"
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

#[test]
fn a_second_engine_refuses_to_steal_a_live_socket() {
    let (directory, socket) = temp_socket("singleton");
    let mut server = start_server(&socket, directory);
    assert!(
        wait_for_socket(&mut server, Duration::from_secs(5)),
        "the first server did not bind {}",
        socket.display()
    );
    assert!(
        status_reply(&socket).contains("\"ok\":1"),
        "the first engine must answer status"
    );

    let mut second = Command::new(env!("CARGO_BIN_EXE_jawn-video"))
        .arg("--serve")
        .arg("--socket")
        .arg(&socket)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn the second jawn-video --serve");
    let deadline = Instant::now() + Duration::from_secs(5);
    let exited = loop {
        if let Some(status) = second.try_wait().expect("poll the second engine") {
            break status;
        }
        if Instant::now() >= deadline {
            let _ = second.kill();
            panic!("the second engine did not refuse the live socket");
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    assert!(
        !exited.success(),
        "the second engine must exit non-zero beside a live one: {exited}"
    );
    let mut stderr = String::new();
    if let Some(mut pipe) = second.stderr.take() {
        pipe.read_to_string(&mut stderr).expect("read its stderr");
    }
    assert!(
        stderr.contains("another engine"),
        "the second engine must say another engine is serving: {stderr:?}"
    );

    assert!(
        status_reply(&socket).contains("\"ok\":1"),
        "the first engine must still answer after the refused steal"
    );
}

#[test]
fn a_stale_socket_file_is_replaced() {
    let (directory, socket) = temp_socket("stale");
    std::fs::create_dir_all(&directory).expect("create the socket directory");
    std::fs::write(&socket, b"not a socket").expect("leave a stale file at the socket path");
    let _server = start_server(&socket, directory);
    // The stale file is already at the path, so `exists()` cannot prove the
    // server bound; only a status answer can.
    assert!(
        wait_for_status(&socket, Duration::from_secs(5)).contains("\"ok\":1"),
        "status reply was not ok after replacing the stale file"
    );
}

#[test]
fn an_oversized_line_is_refused_and_the_engine_survives() {
    let (directory, socket) = temp_socket("oversize");
    let mut server = start_server(&socket, directory);
    assert!(
        wait_for_socket(&mut server, Duration::from_secs(5)),
        "the server did not bind {}",
        socket.display()
    );

    let stream = UnixStream::connect(&socket).expect("connect to the control socket");
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .expect("set a read timeout");
    stream
        .set_write_timeout(Some(Duration::from_secs(5)))
        .expect("set a write timeout");
    let mut writer = stream.try_clone().expect("clone the client stream");
    let mut reader = BufReader::new(stream);
    // Well past the 4 MiB cap, with no newline: the server replies with an
    // error and closes this client, so the write itself may fail partway.
    let oversized = vec![b'a'; 4 * 1024 * 1024 + 1024 * 1024];
    let _ = writer.write_all(&oversized);
    let _ = writer.flush();
    let mut reply = String::new();
    reader
        .read_line(&mut reply)
        .expect("read the refusal of the oversized line");
    assert!(
        reply.contains("\"ok\":0") && reply.contains("too large"),
        "the oversized line must be refused: {reply:?}"
    );
    drop(writer);
    drop(reader);

    assert!(
        status_reply(&socket).contains("\"ok\":1"),
        "the engine must still answer after refusing the oversized line"
    );
}

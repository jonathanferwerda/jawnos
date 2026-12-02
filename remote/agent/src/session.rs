//! The customer-side session fetch.
//!
//! The thejunderground.com page saves the agent as
//! `JawnOS-Remote-Agent-<token>.exe` after the person spends their code. On
//! first run the agent reads that token from its own filename (or `--session`)
//! and asks the switch for the room and one-use pass the code was minted
//! beside: `GET /v1/remote/session?t=<token>`. The switch answers only the
//! address that spent the code. This is a small blocking HTTPS GET that runs
//! before the tokio runtime; it never writes the pass to a log.

use std::io::{Read, Write};
use std::net::TcpStream;

use serde_json::Value;

const PREFIX: &str = "JawnOS-Remote-Agent-";
const EXE_SUFFIX: &str = ".exe";

/// The room and one-use pass the switch holds for a spent code.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Session {
    pub handle: String,
    pub room: String,
    pub pass: String,
}

/// The token in `JawnOS-Remote-Agent-<token>.exe`. The prefix and suffix compare
/// without case because Windows filenames do; the token keeps its own case. A
/// name without the prefix is `None`, so a plain `remote-agent.exe` never
/// tries to fetch a session.
pub fn token_from_exe_name(name: &str) -> Option<String> {
    let lower = name.to_ascii_lowercase();
    let prefix = PREFIX.to_ascii_lowercase();
    if !lower.starts_with(&prefix) || !lower.ends_with(EXE_SUFFIX) {
        return None;
    }
    let token = &name[prefix.len()..name.len() - EXE_SUFFIX.len()];
    let token = token.trim();
    if token.is_empty()
        || !token
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
    {
        return None;
    }
    Some(token.to_string())
}

pub fn token_from_exe() -> Option<String> {
    let exe = std::env::current_exe().ok()?;
    let name = exe.file_name()?.to_string_lossy().into_owned();
    token_from_exe_name(&name)
}

/// The switch's session URL for a token. A bare host is taken as `https://`; an
/// explicit `http://` is kept for a loopback test.
pub fn session_url(switch: &str, token: &str) -> Result<String, String> {
    let base = switch.trim().trim_end_matches('/');
    if base.is_empty() {
        return Err("the switch address is empty".to_string());
    }
    let base = if base.starts_with("http://") || base.starts_with("https://") {
        base.to_string()
    } else {
        format!("https://{base}")
    };
    if token.is_empty() {
        return Err("the session token is empty".to_string());
    }
    Ok(format!(
        "{base}/v1/remote/session?t={}",
        crate::transport::percent_encode(token)
    ))
}

/// Parse the switch's session reply. A refusal becomes an `Err` carrying the
/// switch's code so the run can say `not_found` rather than "bad JSON".
pub fn parse_session(body: &str) -> Result<Session, String> {
    let value: Value = serde_json::from_str(body)
        .map_err(|_| "the switch did not answer with JSON".to_string())?;
    let obj = value
        .as_object()
        .ok_or_else(|| "the switch did not answer with a session".to_string())?;
    if obj.get("ok").and_then(Value::as_bool) != Some(true) {
        let code = obj
            .get("error")
            .and_then(|error| error.get("code"))
            .and_then(Value::as_str)
            .or_else(|| obj.get("error").and_then(Value::as_str))
            .unwrap_or("the switch refused the session");
        return Err(code.to_string());
    }
    let text = |key: &str| obj.get(key).and_then(Value::as_str).map(str::to_string);
    let handle = text("handle").ok_or_else(|| "the session names no house".to_string())?;
    let room = text("room").ok_or_else(|| "the session names no room".to_string())?;
    let pass = text("pass").ok_or_else(|| "the session has no pass".to_string())?;
    if handle.is_empty() || room.is_empty() || pass.is_empty() {
        return Err("the session is incomplete".to_string());
    }
    Ok(Session { handle, room, pass })
}

/// Fetch and parse the session. The socket work is host-only; the pure pieces
/// above are unit-tested everywhere.
pub fn fetch_session(url: &str, insecure: bool, timeout_secs: u64) -> Result<Session, String> {
    let body = get_json(url, insecure, timeout_secs)?;
    parse_session(&body)
}

// ---- a minimal blocking HTTPS GET -----------------------------------------

struct Target {
    https: bool,
    host: String,
    port: u16,
    path: String,
}

fn parse_target(url: &str) -> Result<Target, String> {
    let (https, rest) = if let Some(rest) = url.strip_prefix("https://") {
        (true, rest)
    } else if let Some(rest) = url.strip_prefix("http://") {
        (false, rest)
    } else {
        return Err("the session url must start with https:// or http://".to_string());
    };
    let (authority, path) = match rest.find('/') {
        Some(i) => (&rest[..i], &rest[i..]),
        None => (rest, "/"),
    };
    if authority.is_empty() {
        return Err("the session url names no host".to_string());
    }
    let (host, port) = if let Some(inside) = authority.strip_prefix('[') {
        let end = inside
            .find(']')
            .ok_or_else(|| "the session url has a bad IPv6 address".to_string())?;
        let host = &inside[..end];
        let after = &inside[end + 1..];
        let port = after
            .strip_prefix(':')
            .and_then(|p| p.parse::<u16>().ok())
            .unwrap_or(443);
        (host.to_string(), port)
    } else if let Some((h, p)) = authority.rsplit_once(':') {
        if !p.is_empty() && p.chars().all(|c| c.is_ascii_digit()) {
            let port = p.parse::<u16>().map_err(|_| "bad port".to_string())?;
            (h.to_string(), port)
        } else {
            (authority.to_string(), 443)
        }
    } else {
        (authority.to_string(), 443)
    };
    let port = if !https && port == 443 { 80 } else { port };
    Ok(Target {
        https,
        host,
        port,
        path: path.to_string(),
    })
}

fn get_json(url: &str, insecure: bool, timeout_secs: u64) -> Result<String, String> {
    request_json(url, "GET", None, insecure, timeout_secs)
}

/// A blocking HTTPS `POST` with a JSON body, over the same transport as the
/// token fetch. The help mint (`POST /v1/remote/help`) uses it.
pub fn post_json(
    url: &str,
    body: &str,
    insecure: bool,
    timeout_secs: u64,
) -> Result<String, String> {
    request_json(url, "POST", Some(body), insecure, timeout_secs)
}

fn request_json(
    url: &str,
    method: &str,
    body: Option<&str>,
    insecure: bool,
    timeout_secs: u64,
) -> Result<String, String> {
    let target = parse_target(url)?;
    let host_header = if target.port == 443 || target.port == 80 {
        target.host.clone()
    } else {
        format!("{}:{}", target.host, target.port)
    };
    let body = body.unwrap_or("");
    let content = if method == "POST" {
        format!(
            "Content-Type: application/json\r\nContent-Length: {}\r\n",
            body.len()
        )
    } else {
        String::new()
    };
    let request = format!(
        "{method} {} HTTP/1.1\r\nHost: {}\r\nAccept: application/json\r\n{content}Connection: close\r\nUser-Agent: jawnos-remote-agent\r\n\r\n{body}",
        target.path, host_header
    );

    let raw = if target.https {
        let mut builder = native_tls::TlsConnector::builder();
        if insecure {
            builder.danger_accept_invalid_certs(true);
        }
        let connector = builder.build().map_err(|e| format!("tls: {e}"))?;
        let stream = TcpStream::connect((target.host.as_str(), target.port))
            .map_err(|e| format!("cannot reach {}: {}", target.host, e))?;
        stream
            .set_read_timeout(Some(std::time::Duration::from_secs(timeout_secs)))
            .ok();
        stream
            .set_write_timeout(Some(std::time::Duration::from_secs(timeout_secs)))
            .ok();
        let mut tls = connector
            .connect(&target.host, stream)
            .map_err(|e| format!("cannot secure the connection to {}: {}", target.host, e))?;
        tls.write_all(request.as_bytes())
            .map_err(|e| format!("write failed: {e}"))?;
        let mut buf = Vec::new();
        tls.read_to_end(&mut buf)
            .map_err(|e| format!("read failed: {e}"))?;
        buf
    } else {
        let mut stream = TcpStream::connect((target.host.as_str(), target.port))
            .map_err(|e| format!("cannot reach {}: {}", target.host, e))?;
        stream
            .set_read_timeout(Some(std::time::Duration::from_secs(timeout_secs)))
            .ok();
        stream
            .set_write_timeout(Some(std::time::Duration::from_secs(timeout_secs)))
            .ok();
        stream
            .write_all(request.as_bytes())
            .map_err(|e| format!("write failed: {e}"))?;
        let mut buf = Vec::new();
        stream
            .read_to_end(&mut buf)
            .map_err(|e| format!("read failed: {e}"))?;
        buf
    };

    let (status, body) = parse_response(&raw)?;
    if status != 200 {
        return Err(format!("the switch answered {status}"));
    }
    Ok(body)
}

fn parse_response(raw: &[u8]) -> Result<(u16, String), String> {
    let split =
        find_headers_end(raw).ok_or_else(|| "the switch sent no http headers".to_string())?;
    let head = &raw[..split];
    let body = &raw[split + 4..];
    let head_str = String::from_utf8_lossy(head);
    let mut lines = head_str.split("\r\n");
    let status_line = lines.next().unwrap_or("");
    let status: u16 = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .ok_or_else(|| "the switch sent no http status".to_string())?;
    let mut content_length: Option<usize> = None;
    let mut chunked = false;
    for line in lines {
        let lower = line.to_ascii_lowercase();
        if let Some(v) = lower.strip_prefix("content-length:") {
            content_length = v.trim().parse::<usize>().ok();
        }
        if lower.starts_with("transfer-encoding:") && lower.contains("chunked") {
            chunked = true;
        }
    }
    let body: Vec<u8> = if chunked {
        decode_chunked(body)?
    } else if let Some(n) = content_length {
        if body.len() < n {
            body.to_vec()
        } else {
            body[..n].to_vec()
        }
    } else {
        body.to_vec()
    };
    Ok((status, String::from_utf8_lossy(&body).into_owned()))
}

fn find_headers_end(raw: &[u8]) -> Option<usize> {
    raw.windows(4).position(|w| w == b"\r\n\r\n")
}

fn decode_chunked(mut body: &[u8]) -> Result<Vec<u8>, String> {
    let mut out = Vec::new();
    loop {
        let line_end = match find_crlf(body) {
            Some(i) => i,
            None => break,
        };
        let size_line = String::from_utf8_lossy(&body[..line_end]);
        let size_str = size_line.split(';').next().unwrap_or("").trim();
        let size = usize::from_str_radix(size_str, 16).map_err(|_| "bad chunk size".to_string())?;
        body = &body[line_end + 2..];
        if size == 0 {
            break;
        }
        if body.len() < size {
            out.extend_from_slice(body);
            break;
        }
        out.extend_from_slice(&body[..size]);
        body = &body[size..];
        if body.starts_with(b"\r\n") {
            body = &body[2..];
        }
    }
    Ok(out)
}

fn find_crlf(body: &[u8]) -> Option<usize> {
    body.windows(2).position(|w| w == b"\r\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_token_rides_the_filename() {
        assert_eq!(
            token_from_exe_name("JawnOS-Remote-Agent-AbC-123_x.exe").as_deref(),
            Some("AbC-123_x")
        );
        assert_eq!(
            token_from_exe_name("jawnos-remote-agent-abc.EXE").as_deref(),
            Some("abc")
        );
        assert_eq!(token_from_exe_name("remote-agent.exe"), None);
        assert_eq!(token_from_exe_name("JawnOS-Remote-Agent-.exe"), None);
        assert_eq!(token_from_exe_name("JawnOS-Remote-Agent-ab cd.exe"), None);
        assert_eq!(token_from_exe_name("JawnOS-Remote-Agent-abc"), None);
    }

    #[test]
    fn the_session_url_names_the_switch_path() {
        assert_eq!(
            session_url("thejunderground.com", "abc/def").unwrap(),
            "https://thejunderground.com/v1/remote/session?t=abc%2Fdef"
        );
        assert_eq!(
            session_url("https://thejunderground.com/", "abc").unwrap(),
            "https://thejunderground.com/v1/remote/session?t=abc"
        );
        assert_eq!(
            session_url("http://127.0.0.1:4100", "abc").unwrap(),
            "http://127.0.0.1:4100/v1/remote/session?t=abc"
        );
    }

    #[test]
    fn a_good_reply_names_room_and_pass() {
        let s = parse_session(
            r#"{"ok":true,"handle":"dev","room":"remote-abc","pass":"JG1.x","expires":1}"#,
        )
        .unwrap();
        assert_eq!(s.handle, "dev");
        assert_eq!(s.room, "remote-abc");
        assert_eq!(s.pass, "JG1.x");
    }

    #[test]
    fn a_refusal_carries_the_switch_code() {
        assert_eq!(
            parse_session(r#"{"error":{"code":"not_found"}}"#),
            Err("not_found".to_string())
        );
        assert_eq!(
            parse_session(r#"{"error":"expired"}"#),
            Err("expired".to_string())
        );
    }

    #[test]
    fn an_incomplete_reply_is_refused() {
        assert!(parse_session(r#"{"ok":true,"handle":"dev","pass":"x"}"#).is_err());
        assert!(parse_session("not json").is_err());
    }

    #[test]
    fn a_content_length_body_is_read_exactly() {
        let raw = b"HTTP/1.1 200 OK\r\nContent-Length: 14\r\n\r\n{\"ok\":1,\"a\":1}";
        let (status, body) = parse_response(raw).unwrap();
        assert_eq!(status, 200);
        assert_eq!(body, "{\"ok\":1,\"a\":1}");
    }

    #[test]
    fn a_chunked_body_is_decoded() {
        let raw = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\n{\"ok\"\r\n3\r\n:1}\r\n0\r\n\r\n";
        let (status, body) = parse_response(raw).unwrap();
        assert_eq!(status, 200);
        assert_eq!(body, "{\"ok\":1}");
    }

    #[test]
    fn a_target_splits_host_port_and_scheme() {
        let t = parse_target("https://thejunderground.com/v1/remote/session?t=x").unwrap();
        assert!(t.https);
        assert_eq!(t.host, "thejunderground.com");
        assert_eq!(t.port, 443);
        assert_eq!(t.path, "/v1/remote/session?t=x");
        let t = parse_target("http://127.0.0.1:4100/v1/remote/session?t=x").unwrap();
        assert!(!t.https);
        assert_eq!(t.port, 4100);
    }
}

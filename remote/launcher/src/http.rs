//! A minimal blocking HTTPS GET, enough for one small JSON reply from the
//! House. This is deliberately tiny: `native-tls` (schannel on Windows, OpenSSL
//! elsewhere) gives the TLS and the platform trust store; the rest is an HTTP/1.1
//! request with `Connection: close`.
//!
//! The response *parser* is pure and unit-tested (content-length, chunked and
//! close-delimited bodies); only the socket work needs a real host.

use std::io::{Read, Write};
use std::net::TcpStream;

/// The parts of a `scheme://host[:port][/path]` URL this client needs.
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
        return Err("the invite url must start with https:// or http://".to_string());
    };
    let (authority, path) = match rest.find('/') {
        Some(i) => (&rest[..i], &rest[i..]),
        None => (rest, "/"),
    };
    if authority.is_empty() {
        return Err("the invite url names no host".to_string());
    }
    // Split host and port, honouring an IPv6 literal in brackets.
    let (host, port) = if let Some(inside) = authority.strip_prefix('[') {
        // [::1]:port or [::1]
        let end = inside
            .find(']')
            .ok_or_else(|| "the invite url has a bad IPv6 address".to_string())?;
        let host = &inside[..end];
        let after = &inside[end + 1..];
        let port = after
            .strip_prefix(':')
            .and_then(|p| p.parse::<u16>().ok())
            .unwrap_or(443);
        (host.to_string(), port)
    } else if let Some((h, p)) = authority.rsplit_once(':') {
        // Only treat the tail as a port when it is really a number.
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

/// Fetch `url` and return the body of a 200 reply. Any other status is an error
/// carrying the status code so the caller can say "the house answered 404".
pub fn get_json(url: &str, insecure: bool, timeout_secs: u64) -> Result<String, String> {
    let target = parse_target(url)?;
    let host_header = if target.port == 443 || target.port == 80 {
        target.host.clone()
    } else {
        format!("{}:{}", target.host, target.port)
    };
    let request = format!(
        "GET {} HTTP/1.1\r\nHost: {}\r\nAccept: application/json\r\nConnection: close\r\nUser-Agent: jawnos-remote-launcher\r\n\r\n",
        target.path, host_header
    );

    let raw = if target.https {
        let mut builder = native_tls::TlsConnector::builder();
        if insecure {
            // Test-only: a house that serves a self-signed certificate during a
            // trial. Never the default; the caller must ask for it explicitly.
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
        return Err(format!("the house answered {status}"));
    }
    Ok(body)
}

/// Split a raw HTTP/1.1 response into its status code and body, handling a
/// content-length body, a chunked body, and a body that ends when the socket
/// closes. Pure, so it is unit-tested with hand-written byte strings.
pub fn parse_response(raw: &[u8]) -> Result<(u16, String), String> {
    let split = find_headers_end(raw).ok_or_else(|| "the house sent no http headers".to_string())?;
    let head = &raw[..split];
    let body = &raw[split + 4..];
    let head_str = String::from_utf8_lossy(head);
    let mut lines = head_str.split("\r\n");
    let status_line = lines.next().unwrap_or("");
    let status: u16 = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .ok_or_else(|| "the house sent no http status".to_string())?;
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
        let size = usize::from_str_radix(size_str, 16)
            .map_err(|_| "bad chunk size".to_string())?;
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
        // Drop the trailing CRLF after the chunk data when present.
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
    fn a_close_delimited_body_is_the_rest() {
        let raw = b"HTTP/1.1 200 OK\r\n\r\n{\"ok\":1}";
        let (status, body) = parse_response(raw).unwrap();
        assert_eq!(status, 200);
        assert_eq!(body, "{\"ok\":1}");
    }

    #[test]
    fn a_non_200_status_is_reported() {
        let raw = b"HTTP/1.1 404 Not Found\r\nContent-Length: 2\r\n\r\n{}";
        let (status, _) = parse_response(raw).unwrap();
        assert_eq!(status, 404);
    }

    #[test]
    fn a_target_splits_host_port_and_scheme() {
        let t = parse_target("https://house.example.com:8443/invite/ABCD1234").unwrap();
        assert!(t.https);
        assert_eq!(t.host, "house.example.com");
        assert_eq!(t.port, 8443);
        assert_eq!(t.path, "/invite/ABCD1234");
        let t = parse_target("http://127.0.0.1:3000/invite/ABCD1234").unwrap();
        assert!(!t.https);
        assert_eq!(t.port, 3000);
        let t = parse_target("https://house.example.com/invite/ABCD1234").unwrap();
        assert_eq!(t.port, 443);
    }
}

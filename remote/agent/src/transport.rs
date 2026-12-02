//! URL and encoding helpers shared by `--serve` and the switch room.
//!
//! The switch room's grant is a bearer credential in the URL (`?grant=`), and
//! the room WebSocket path is `/v1/rooms/<handle>/<room>/ws` (see
//! `TRANSPORT.md`). Keeping the URL rules here means the checkpoint viewer and
//! the switch take the same shape from one function.

/// Anything beyond loopback is TLS-only per the contract. Catching a plaintext
/// `ws://` remote here names the mistake instead of letting a grant cross the
/// wire in the clear.
pub fn require_tls_for_remote(url: &str) -> Result<(), String> {
    if let Some(rest) = url.strip_prefix("ws://") {
        let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
        let host = if let Some(rest) = authority.strip_prefix('[') {
            rest.split(']').next().unwrap_or("")
        } else {
            authority
                .rsplit_once(':')
                .map(|(host, _)| host)
                .unwrap_or(authority)
        };
        if !matches!(host, "127.0.0.1" | "localhost" | "::1") {
            return Err("wss:// is required beyond loopback".to_string());
        }
        return Ok(());
    }
    if !url.starts_with("wss://") {
        return Err("url must start with ws:// or wss://".to_string());
    }
    Ok(())
}

pub fn with_grant(url: &str, grant: &str) -> String {
    // A URL the switch minted already carries its grant (and may carry other
    // query parameters). It is authoritative; never stack a second grant.
    if url.contains("grant=") {
        return url.to_string();
    }
    let separator = if url.contains('?') { '&' } else { '?' };
    format!("{url}{separator}grant={}", percent_encode(grant))
}

pub fn percent_encode(value: &str) -> String {
    use std::fmt::Write;
    let mut out = String::with_capacity(value.len());
    for byte in value.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => {
                out.push(byte as char);
            }
            _ => {
                let _ = write!(out, "%{byte:02X}");
            }
        }
    }
    out
}

/// Resolve `--room` into the switch's room socket URL.
///
/// `base` may be the switch origin (`wss://thejunderground.com`), an `https://`
/// origin, or an already-complete `/v1/rooms/<handle>/<room>/ws` URL. A bare
/// origin needs `--handle` and `--room-name`. A query string on the input is
/// dropped; `with_grant` appends the pass.
pub fn room_ws_url(
    base: &str,
    handle: Option<&str>,
    room: Option<&str>,
) -> Result<String, String> {
    let upgraded = if let Some(rest) = base.strip_prefix("https://") {
        format!("wss://{rest}")
    } else if let Some(rest) = base.strip_prefix("http://") {
        format!("ws://{rest}")
    } else {
        base.to_string()
    };

    let path = upgraded
        .split('?')
        .next()
        .unwrap_or("")
        .trim_end_matches('/')
        .to_string();

    if path.contains("/v1/rooms/") {
        let path = if path.ends_with("/ws") {
            path
        } else {
            format!("{path}/ws")
        };
        require_tls_for_remote(&path)?;
        return Ok(path);
    }

    let (handle, room) = match (handle, room) {
        (Some(handle), Some(room)) if !handle.is_empty() && !room.is_empty() => (handle, room),
        _ => {
            return Err(
                "--room <origin> needs --handle <h> and --room-name <r> \
                 (or give the full /v1/rooms/<h>/<r>/ws URL)"
                    .to_string(),
            );
        }
    };

    let url = format!(
        "{path}/v1/rooms/{}/{}/ws",
        percent_encode(handle),
        percent_encode(room)
    );
    require_tls_for_remote(&url)?;
    Ok(url)
}

/// Compact uppercase hex, no separators: the framing for a picture carried over
/// the proposed `data` relay (see `TRANSPORT.md`). `protocol::hex` is the
/// space-separated display form and is not suitable for a payload.
pub fn encode_hex(bytes: &[u8]) -> String {
    use std::fmt::Write;
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        let _ = write!(out, "{byte:02X}");
    }
    out
}

pub fn decode_hex(text: &str) -> Result<Vec<u8>, String> {
    if text.len() % 2 != 0 {
        return Err("odd-length hex".to_string());
    }
    let mut out = Vec::with_capacity(text.len() / 2);
    let bytes = text.as_bytes();
    for pair in bytes.chunks(2) {
        let hi = hex_nibble(pair[0])?;
        let lo = hex_nibble(pair[1])?;
        out.push((hi << 4) | lo);
    }
    Ok(out)
}

fn hex_nibble(byte: u8) -> Result<u8, String> {
    match byte {
        b'0'..=b'9' => Ok(byte - b'0'),
        b'a'..=b'f' => Ok(byte - b'a' + 10),
        b'A'..=b'F' => Ok(byte - b'A' + 10),
        _ => Err(format!("not a hex digit: {}", byte as char)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn grant_is_appended_and_encoded() {
        assert_eq!(
            with_grant("wss://house/agent", "a b&c"),
            "wss://house/agent?grant=a%20b%26c"
        );
        assert_eq!(
            with_grant("wss://house/agent?x=1", "abc"),
            "wss://house/agent?x=1&grant=abc"
        );
    }

    #[test]
    fn an_existing_grant_is_kept_not_stacked() {
        assert_eq!(
            with_grant("wss://house/room/ws?grant=kept&role=agent", "new"),
            "wss://house/room/ws?grant=kept&role=agent"
        );
    }

    #[test]
    fn plaintext_is_loopback_only() {
        assert!(require_tls_for_remote("ws://127.0.0.1:3000/agent").is_ok());
        assert!(require_tls_for_remote("ws://localhost:3000/agent").is_ok());
        assert!(require_tls_for_remote("ws://[::1]:3000/agent").is_ok());
        assert!(require_tls_for_remote("ws://house.example/agent").is_err());
        assert!(require_tls_for_remote("wss://house.example/agent").is_ok());
        assert!(require_tls_for_remote("https://house.example/agent").is_err());
    }

    #[test]
    fn a_room_origin_builds_the_switch_path() {
        assert_eq!(
            room_ws_url("wss://thejunderground.com", Some("alpha"), Some("lobby")).unwrap(),
            "wss://thejunderground.com/v1/rooms/alpha/lobby/ws"
        );
        assert_eq!(
            room_ws_url("https://thejunderground.com/", Some("alpha"), Some("lobby")).unwrap(),
            "wss://thejunderground.com/v1/rooms/alpha/lobby/ws"
        );
    }

    #[test]
    fn a_complete_room_url_is_kept_and_its_query_dropped() {
        assert_eq!(
            room_ws_url(
                "wss://house/v1/rooms/alpha/lobby/ws?grant=old",
                None,
                None
            )
            .unwrap(),
            "wss://house/v1/rooms/alpha/lobby/ws"
        );
        assert_eq!(
            room_ws_url("wss://house/v1/rooms/alpha/lobby", None, None).unwrap(),
            "wss://house/v1/rooms/alpha/lobby/ws"
        );
    }

    #[test]
    fn an_origin_without_a_room_is_an_error() {
        assert!(room_ws_url("wss://house", None, None).is_err());
        assert!(room_ws_url("ws://house", Some("alpha"), Some("lobby")).is_err());
    }

    #[test]
    fn hex_round_trips() {
        let bytes = [0x00u8, 0xFF, 0x44, 0x49, 0x56, 0x4D];
        assert_eq!(encode_hex(&bytes), "00FF4449564D");
        assert_eq!(decode_hex("00FF4449564D").unwrap(), bytes);
        assert!(decode_hex("ABC").is_err());
        assert!(decode_hex("ZZ").is_err());
    }
}

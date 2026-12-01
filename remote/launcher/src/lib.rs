//! The launcher's pure half: everything that can be decided without a network
//! or a screen. The binary (`main.rs`) does the HTTPS fetch and starts the agent;
//! this module turns a typed code and a house address into the exact request,
//! and turns the House's reply into the exact `remote-agent` command line.
//!
//! Keeping it pure lets `cargo test` prove the logic on a Linux build machine
//! (there is no C# or Windows toolchain there), which is the same split the
//! agent uses for its protocol.

use serde_json::Value;

pub mod http;

/// The facts the House hands back from `/invite/<code>` and the launcher needs
/// to start the agent. The pass is secret: it is carried here only long enough
/// to be put on the agent's command line and is never logged.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Invite {
    /// The switch room socket URL without the grant, e.g.
    /// `wss://switch/v1/rooms/<house>/<room>/ws`. The agent appends the pass.
    pub room: String,
    /// The same socket URL with the one-use pass already in the query string.
    /// Kept as a fallback for a House that returns only this.
    pub agent_ws: String,
    /// The one-use bearer pass the agent spends at the switch.
    pub pass: String,
    /// When the pass and room stop being valid (epoch seconds), if given.
    pub expires: i64,
}

/// A code is exactly eight upper-case ASCII letters and digits. The House mints
/// it from the same alphabet, so anything else is a typo and is refused before
/// any request is made.
pub fn validate_code(code: &str) -> bool {
    let bytes = code.as_bytes();
    bytes.len() == 8
        && bytes
            .iter()
            .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit())
}

/// Normalise a typed code: trim, upper-case, and drop spaces and dashes, so a
/// code read out as "4QZ2 M8XK" or "4qz2-m8xk" still matches. Returns the
/// normalised string; `validate_code` decides whether it is acceptable.
pub fn normalize_code(raw: &str) -> String {
    raw.chars()
        .filter(|c| !c.is_whitespace() && *c != '-')
        .map(|c| c.to_ascii_uppercase())
        .collect()
}

/// A host is loopback when it is `127.0.0.1`, `localhost` or `[::1]`. Only a
/// loopback house may be reached over plain `http://`, matching the agent's
/// `require_tls_for_remote` rule; a House across the network must be `https`.
fn is_loopback_host(authority: &str) -> bool {
    let host = if let Some(rest) = authority.strip_prefix('[') {
        rest.split(']').next().unwrap_or("")
    } else {
        authority
            .rsplit_once(':')
            .map(|(h, _)| h)
            .unwrap_or(authority)
    };
    matches!(host, "127.0.0.1" | "localhost" | "::1")
}

/// Build the invite URL the launcher fetches.
///
/// `house` may be written as `host`, `host:port`, `https://host[:port]`,
/// `http://host[:port]`, or with a trailing slash. The result is always
/// `…/invite/<CODE>` at the root of that origin: the operator's Start shows the
/// code and the House is the address the customer was given. A plain `http://`
/// is kept only for a loopback house, where there is no certificate to trust
/// (the same test path the agent allows); every other case is upgraded to
/// `https://` so a pass never crosses the wire in the clear.
pub fn build_invite_url(house: &str, code: &str) -> Result<String, String> {
    let house = house.trim();
    if house.is_empty() {
        return Err("enter the house address".to_string());
    }
    let code = normalize_code(code);
    if !validate_code(&code) {
        return Err("the invite code must be eight letters and digits".to_string());
    }
    // Split an explicit scheme off the front.
    let (explicit_scheme, rest) = if let Some(rest) = house.strip_prefix("https://") {
        (Some("https"), rest)
    } else if let Some(rest) = house.strip_prefix("http://") {
        (Some("http"), rest)
    } else {
        (None, house)
    };
    let authority = rest.trim_end_matches('/');
    // Keep any path off: the invite lives at the origin root.
    let authority = authority.split('/').next().unwrap_or("");
    if authority.is_empty() {
        return Err("enter the house address".to_string());
    }
    let scheme = match explicit_scheme {
        Some("http") if is_loopback_host(authority) => "http",
        _ => "https",
    };
    Ok(format!("{scheme}://{authority}/invite/{code}"))
}

/// Parse the House's JSON reply. A `{ "ok": 0, "error": "…" }` reply becomes an
/// `Err` carrying that message (the launcher shows it: "expired or used",
/// "too many tries"); a good reply must name both a room and a pass, or it is
/// refused rather than started with a half-filled command line.
pub fn parse_invite(body: &str) -> Result<Invite, String> {
    let value: Value = serde_json::from_str(body)
        .map_err(|_| "the house did not answer with an invite".to_string())?;
    let obj = value
        .as_object()
        .ok_or_else(|| "the house did not answer with an invite".to_string())?;
    let ok = obj.get("ok").and_then(Value::as_i64).unwrap_or(0);
    if ok != 1 {
        let msg = obj
            .get("error")
            .and_then(Value::as_str)
            .unwrap_or("this code has expired or was already used");
        return Err(msg.to_string());
    }
    let text = |key: &str| -> String {
        obj.get(key)
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string()
    };
    let room = text("room");
    let agent_ws = text("agent_ws");
    let pass = text("pass");
    let expires = obj.get("expires").and_then(Value::as_i64).unwrap_or(0);
    if pass.is_empty() {
        return Err("the house did not return a pass".to_string());
    }
    if room.is_empty() && agent_ws.is_empty() {
        return Err("the house did not return a room".to_string());
    }
    Ok(Invite {
        room,
        agent_ws,
        pass,
        expires,
    })
}

/// The exact arguments to hand `remote-agent`. Prefer the bare room URL and pass
/// the token separately: the agent's `room_ws_url` strips any query and appends
/// `grant=<pass>` itself. If the House returned only the fully-granted socket
/// URL, fall back to it (the same stripping/append still yields one grant).
pub fn agent_args(invite: &Invite) -> Vec<String> {
    let room = if invite.room.is_empty() {
        &invite.agent_ws
    } else {
        &invite.room
    };
    vec![
        "--room".to_string(),
        room.clone(),
        "--pass".to_string(),
        invite.pass.clone(),
    ]
}

/// A secret-free one-line summary of what was redeemed, for the launcher's own
/// stderr log. The pass must never appear here; the code has already been spent
/// by the time this is printed, and the room slug is not secret.
pub fn describe_invite(invite: &Invite) -> String {
    format!(
        "redeemed: room={} expires={}",
        if invite.room.is_empty() {
            "(granted url)"
        } else {
            &invite.room
        },
        invite.expires
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_good_code_is_eight_upper_alnum() {
        assert!(validate_code("4QZ2M8XK"));
        assert!(validate_code("ABCD1234"));
        assert!(!validate_code("abcd1234")); // not normalised yet
        assert!(!validate_code("ABCD123")); // seven
        assert!(!validate_code("ABCD12345")); // nine
        assert!(!validate_code("ABCD-123"));
        assert!(!validate_code(""));
    }

    #[test]
    fn typed_codes_normalise() {
        assert_eq!(normalize_code(" 4qz2 m8xk "), "4QZ2M8XK");
        assert_eq!(normalize_code("4qz2-m8xk"), "4QZ2M8XK");
        assert_eq!(normalize_code("4QZ2M8XK"), "4QZ2M8XK");
    }

    #[test]
    fn a_bare_host_becomes_https() {
        assert_eq!(
            build_invite_url("house.example.com", "4QZ2M8XK").unwrap(),
            "https://house.example.com/invite/4QZ2M8XK"
        );
        assert_eq!(
            build_invite_url("house.example.com:8443/", "4QZ2M8XK").unwrap(),
            "https://house.example.com:8443/invite/4QZ2M8XK"
        );
    }

    #[test]
    fn an_http_house_is_upgraded_except_loopback() {
        // A remote http:// is forced to https, so a pass never rides in the clear.
        assert_eq!(
            build_invite_url("http://house.example.com", "4QZ2M8XK").unwrap(),
            "https://house.example.com/invite/4QZ2M8XK"
        );
        // Loopback keeps http, matching the agent's test path.
        assert_eq!(
            build_invite_url("http://127.0.0.1:3000", "4QZ2M8XK").unwrap(),
            "http://127.0.0.1:3000/invite/4QZ2M8XK"
        );
        assert_eq!(
            build_invite_url("http://localhost:3000", "4QZ2M8XK").unwrap(),
            "http://localhost:3000/invite/4QZ2M8XK"
        );
    }

    #[test]
    fn a_bad_code_or_empty_house_is_refused() {
        assert!(build_invite_url("", "4QZ2M8XK").is_err());
        assert!(build_invite_url("house.example.com", "").is_err());
        assert!(build_invite_url("house.example.com", "short").is_err());
    }

    #[test]
    fn a_good_reply_yields_room_and_pass() {
        let json = r#"{"ok":1,"room":"wss://s/v1/rooms/h/r/ws","agent_ws":"wss://s/v1/rooms/h/r/ws?grant=abc","pass":"abc","handle":"h","switch":"https://s","expires":123}"#;
        let inv = parse_invite(json).unwrap();
        assert_eq!(inv.room, "wss://s/v1/rooms/h/r/ws");
        assert_eq!(inv.pass, "abc");
        assert_eq!(inv.expires, 123);
        assert_eq!(
            agent_args(&inv),
            vec![
                "--room".to_string(),
                "wss://s/v1/rooms/h/r/ws".to_string(),
                "--pass".to_string(),
                "abc".to_string()
            ]
        );
    }

    #[test]
    fn a_used_or_expired_reply_surfaces_the_error() {
        let json = r#"{"ok":0,"error":"this code has expired or was already used"}"#;
        let err = parse_invite(json).unwrap_err();
        assert!(err.contains("expired"));
    }

    #[test]
    fn a_reply_without_a_pass_is_refused() {
        let json = r#"{"ok":1,"room":"wss://s/v1/rooms/h/r/ws"}"#;
        assert!(parse_invite(json).is_err());
    }

    #[test]
    fn a_reply_with_no_room_falls_back_to_the_granted_url() {
        let json = r#"{"ok":1,"agent_ws":"wss://s/v1/rooms/h/r/ws?grant=abc","pass":"abc"}"#;
        let inv = parse_invite(json).unwrap();
        assert_eq!(
            agent_args(&inv),
            vec![
                "--room".to_string(),
                "wss://s/v1/rooms/h/r/ws?grant=abc".to_string(),
                "--pass".to_string(),
                "abc".to_string()
            ]
        );
    }

    #[test]
    fn a_non_json_reply_is_refused() {
        assert!(parse_invite("<html>gate</html>").is_err());
    }

    #[test]
    fn the_summary_never_carries_the_pass() {
        let inv = parse_invite(r#"{"ok":1,"room":"wss://s/v1/rooms/h/r/ws","pass":"SECRETPASS"}"#)
            .unwrap();
        let line = describe_invite(&inv);
        assert!(!line.contains("SECRETPASS"));
    }
}
